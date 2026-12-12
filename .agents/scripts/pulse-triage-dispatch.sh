#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
# =============================================================================
# Pulse Triage Dispatch -- Consolidation dispatch, cross-runner advisory lock,
# child issue creation, and backfill sweep.
# =============================================================================
# Extracted from pulse-triage.sh as part of the file-size-debt split
# (parent: GH#21146, child: GH#21326).
#
# Functions in this sub-library:
#   - _consolidation_emit_skip (t3050 — pre-flight skip helper)
#   - _consolidation_count_merged_children (t3050 — pre-flight child PR scanner)
#   - _consolidation_skip_if_resolved (t3050 — pre-flight resolved-parent gate)
#   - _compose_consolidation_worker_instructions
#   - _compose_consolidation_child_body
#   - _ensure_consolidation_labels
#   - _consolidation_lock_marker_body
#   - _consolidation_lock_markers
#   - _consolidation_lock_self_login
#   - _consolidation_lock_label_present
#   - _consolidation_lock_release
#   - _consolidation_lock_acquire
#   - _create_consolidation_child_issue
#   - _post_consolidation_dispatch_comment
#   - _consolidation_ttl_sweep_one
#   - _backfill_stale_consolidation_labels
#
# Usage: source "${SCRIPT_DIR}/pulse-triage-dispatch.sh"
#
# Dependencies:
#   - shared-constants.sh (print_error, print_info, gh_create_issue,
#     gh_issue_comment, gh_issue_list, etc.)
#   - pulse-triage-cache.sh (_gh_idempotent_comment)
#   - pulse-triage-evaluation.sh (_consolidation_child_exists,
#     _consolidation_resolving_pr_exists, _consolidation_substantive_comments,
#     _format_consolidation_comments_section)
#   - LOGFILE, REPOS_JSON, CONSOLIDATION_LOCK_TTL_HOURS,
#     CONSOLIDATION_LOCK_TIEBREAK_WAIT_SEC (set by orchestrator)
#
# Part of aidevops framework: https://aidevops.sh

# Apply strict mode only when executed directly (not when sourced)
[[ "${BASH_SOURCE[0]}" == "${0}" ]] && set -euo pipefail

# Include guard
[[ -n "${_PULSE_TRIAGE_DISPATCH_LIB_LOADED:-}" ]] && return 0
_PULSE_TRIAGE_DISPATCH_LIB_LOADED=1

# Defensive SCRIPT_DIR fallback
if [[ -z "${SCRIPT_DIR:-}" ]]; then
	_lib_path="${BASH_SOURCE[0]%/*}"
	[[ "$_lib_path" == "${BASH_SOURCE[0]}" ]] && _lib_path="."
	SCRIPT_DIR="$(cd "$_lib_path" && pwd)"
	unset _lib_path
fi

# --- Functions ---

#######################################
# t1982: Compose the "What to do" instructions and "Constraints" sections
# for the consolidation-task child body. Called by _compose_consolidation_child_body.
#
# Args: $1=parent_num $2=repo_slug $3=authors_line $4=parent_labels (CSV, optional)
#
# GH#37809: status:blocked records an unresolved dependency or hold, not
# ownership, so a blocked parent hands its successor status:blocked. Ownership
# states (queued/claimed/in-progress/in-review) are never copied.
#######################################
_compose_consolidation_worker_instructions() {
	local parent_num="$1"
	local repo_slug="$2"
	local authors_line="$3"
	local parent_labels="${4:-}"

	local successor_status="status:available"
	local status_rationale="never the parent's ownership status (\`status:queued\`, \`status:claimed\`, \`status:in-progress\`, \`status:in-review\`). Immediately before creating the successor, re-read the parent's labels; if it now carries \`status:blocked\`, use \`status:blocked\` instead, because that label records an unresolved dependency or hold rather than ownership."
	if [[ ",${parent_labels}," == *",status:blocked,"* ]]; then
		successor_status="status:blocked"
		status_rationale="the parent carries \`status:blocked\`, which records an unresolved dependency or hold rather than ownership, so the successor keeps it and stays held until that blocker is resolved. Keep the blocker text in the merged body. Never copy the parent's ownership status (\`status:queued\`, \`status:claimed\`, \`status:in-progress\`, \`status:in-review\`)."
	fi

	cat <<EOF
## What to do

1. **Read the parent body and substantive comments inlined below, fetching any explicitly omitted sources first.** Identify:
   - The original problem statement
   - Scope modifications added by commenters (additions, corrections, clarifications)
   - Resolved questions, rejected ideas, or superseded decisions
   - The final agreed-upon approach

2. **Compose a single coherent issue body** in the aidevops brief format, using the sections listed below (no template file read is needed):
   - \`## What\` — the deliverable
   - \`## Why\` — the problem and rationale
   - \`## How\` — approach with explicit file paths and line references
   - \`## Acceptance Criteria\` — testable checkboxes
   - \`### Files Scope\` — the successor's write surface, one repo-relative path per line and nothing else on the line (\`- EDIT: path/to/file\` or \`- NEW: path/to/file\`). Carry over the parent's scope when present. Read-only references belong in \`## How\`, not here. The pulse holds \`auto-dispatch\` briefs whose scope fails \`pre-dispatch-validator-helper.sh scope-check\`, so prose after a path makes the successor undispatchable.
     Preserve every wildcard path verbatim from every superseded issue, including tool-generated paths such as \`- NEW: todo/<area>/log/*/*/<slug>-*.jsonl\`. You may add a missing marker or adjust Markdown quoting, not change the pattern. Brackets alone (e.g. \`[id]\`) are literal. Never invent a concrete machine, date, timestamp or filename in place of a pattern. Never change an existing \`EDIT:\` entry to \`NEW:\`.
     Check each path against the current default branch before copying its scope marker: use \`git ls-files\` in an up-to-date default-branch checkout or \`gh api\` for that branch's contents. Use \`EDIT:\` when the path already exists on the default branch; use \`NEW:\` only after confirming it is absent. A stale checkout or failed API lookup is not proof of absence.
   - **Runner prerequisites** — copy verbatim every line matching \`^requires-secrets:\` and its runner-prerequisite paragraph from every superseded issue. Keep all source lines (do not replace them with a summary): the runner capability gate unions comma/space-separated names across these lines. Never drop a prerequisite because this consolidation runner lacks the named secret; consolidation itself does not need those credentials.
       - **Quoted directives (GH#38827):** in the inlined sources below, every line-start \`requires-secrets:\`, \`requires-ssh:\`, \`requires-tools:\`, \`requires-loopback-health:\` and \`requires-device:\` line is quoted with a \`> \` prefix, and every \`<!-- aidevops:needs-secrets ... -->\` marker is renamed \`<!-- quoted-parent-directive aidevops:needs-secrets ... -->\`, so this GitHub-only task is not gated on them. Restore each one in the merged spec unquoted (no \`> \` prefix, original marker name) at the start of a line, so the successor keeps its runner gate.
    - \`## Context & Decisions\` — which commenter contributed which insight (attribution matters)
   - \`## Contributors\` — a cc line @-mentioning every author from the list below

   Start the merged body with: \`_Supersedes #${parent_num} — this issue is the consolidated spec._\`
   That marker must be a line by itself, exactly as shown (no extra text, no trailing whitespace); the dispatch gate refuses consolidated successors without it. Put any further lineage (for example "#${parent_num} itself superseded #M") on a separate line, and add one exact marker line per additional superseded issue.

3. **Validate before filing the new consolidated issue.** Save the parent body (inlined or explicitly fetched) verbatim with the Write tool to a worktree-relative file such as \`consolidation-parent-${parent_num}.md\`, plus a separate body file for each additional superseded issue, and save the merged body as \`consolidation-successor.md\`. Do not commit these scratch files. Validate the merged body against ALL sources; a failed check stops publication and parent closure until the merged body is repaired.

**Headless command policy (GH#40663):** every line in the bash blocks below is one complete command; run each as its own single-line Bash call. Run framework helpers by bare name (they are on the worker PATH), never as \`~/...\` or \`\$HOME/...\` paths, and use no shell variables: replace every \`<NEW_NUM>\` and \`<THIS_ISSUE>\` placeholder with the literal issue number before running the command.

Repeat \`--parent N --source <file>\` for each additional superseded issue:

\`\`\`bash
consolidation-contract-validator.py --parent ${parent_num} --source consolidation-parent-${parent_num}.md --successor consolidation-successor.md
\`\`\`

The validator must pass before running the signed creation command below. It checks the exact marker line for every \`--parent\`, verbatim secret lines and prerequisite paragraphs, wildcard scope preservation, and EDIT-to-NEW regressions. Also run \`pre-dispatch-validator-helper.sh scope-check\` on the merged body for ordinary scope syntax validation.

\`\`\`bash
gh-write-helper.sh issue create --repo "${repo_slug}" --title "consolidated: <concise description derived from the merged spec>" --label "consolidated,origin:worker,auto-dispatch,${successor_status},<copy relevant labels from parent, excluding all status:* labels, needs-consolidation, consolidation-task, and origin:interactive>" --body-file consolidation-successor.md
rm -f consolidation-parent-${parent_num}.md consolidation-successor.md
\`\`\`

Delete those scratch body files (and any additional superseded source body files you wrote) right after creating the successor; leaving untracked files in the worktree causes completion verification to reject the run as dirty.

**Tier (t19356):** copy the parent's \`tier:*\` label only when a maintainer set it. If the parent's tier was raised by a \`Cascade Tier Escalation\` comment, use the tier from before that escalation. Escalation is evidence about the parent's failed run, not about the consolidated spec, so the successor must earn \`tier:thinking\` through its own repeated failures.

**Note (GH#18670):** \`origin:worker\` is mandatory on this label list — consolidated issues are pulse-generated artifacts, not interactive maintainer work. Use the signed wrapper above rather than the raw GitHub CLI so the successor retains the managed signature and origin metadata.

**Dispatch handoff:** \`auto-dispatch\` and \`${successor_status}\` are also mandatory. Keep exactly one \`status:*\` label on the successor: \`${successor_status}\` — ${status_rationale} The consolidated successor marker and this explicit handoff must both be present before \`_has_consolidated_label\` permits implementation dispatch; the fill-floor enumerator also needs the available status, and the pre-claim gate holds a \`status:blocked\` successor until its blocker is released.

**Inherited holds (GH#42779):** a \`status:blocked\` successor also keeps the parent's blocked reason label (\`needs-ai-recovery\`, \`needs-dependency\`, \`needs-maintainer-input\`, \`needs-credentials\` or \`needs-source-access\`); a \`status:available\` successor copies none of them. Never copy the parent's stale-recovery or terminal-blocker marker comments: the exact \`_Supersedes\` line is the machine-readable reference that lets blocker recovery surface the inherited hold and \`dispatch-dedup-helper.sh release-stale-recovery\` accept the parent's escalation.

   Record the new issue number; it replaces \`<NEW_NUM>\` in the commands below.

4. **Close every superseded parent and verify each handoff.** Run all five commands below for #${parent_num}, then repeat them for every additional issue passed as \`--parent\` in step 3, substituting that issue number in every command (including dependency repointing and the state check). Every command must succeed:

The fourth command repoints open dependants' blockedBy edges and Blocked-by lines at the successor (GH#35130). The fifth re-reads the parent (GH#37600) and must print exactly: \`closed not_planned\`.

\`\`\`bash
gh issue comment ${parent_num} --repo "${repo_slug}" --body "Superseded by #<NEW_NUM>. The merged spec is inlined on the new issue — continue discussion there."
gh issue edit ${parent_num} --repo "${repo_slug}" --add-label "consolidated" --remove-label "needs-consolidation"
gh issue close ${parent_num} --repo "${repo_slug}" --reason "not planned"
dependency-supersession-repoint-helper.sh repoint "${repo_slug}" ${parent_num} <NEW_NUM>
gh api "repos/${repo_slug}/issues/${parent_num}" --jq '.state + " " + (.state_reason // "")'
\`\`\`

   **Handoff verification (GH#37600):** a parent that still reads \`open\` keeps the \`consolidated\` label while the dispatch gate rejects it, so it consumes dispatch attempts every cycle. If any command above fails or refuses the write (for example a worker target-scope guard on a non-target issue), or any parent re-read is not \`closed not_planned\`, this task has FAILED: do not run step 5 and do not report success. Leave this consolidation task open, record the parent number, the failing command and its output in one comment here, and exit \`BLOCKED\`. Report a reopen observed after your close as evidence, with its event time; do not guess its cause.

5. **Close this consolidation-task issue** only after every parent passed the step 4 verification, with a summary comment. \`<THIS_ISSUE>\` is the number of the consolidation-task issue you were dispatched on:

\`\`\`bash
gh issue comment <THIS_ISSUE> --repo "${repo_slug}" --body "Consolidation complete. Parent: #${parent_num} → New: #<NEW_NUM>. Contributors @-mentioned: ${authors_line}."
gh issue close <THIS_ISSUE> --repo "${repo_slug}" --reason "completed"
\`\`\`

## Constraints

- Read only explicitly omitted source references when the packet size limit prevents inlining them; otherwise do NOT re-read #${parent_num}.
- **Preserve all substantive content.** Merging is not summarising. If a comment adds a constraint, that constraint must appear in the merged body.
- **Checkpoint recovery is never an unconditional requirement** (GH#35871). Name a checkpoint commit or branch as binding only after verifying it is reachable from a remote ref (\`gh api repos/${repo_slug}/commits/<sha>\`), recording the full SHA and ref. Otherwise write: "Best-effort recovery: reuse if reachable; the functional spec is the source of truth; re-implement if unrecoverable." Never forbid re-implementing work that exists only as local commits on one runner.
- **Preserve author attribution** for specific contributions: "per @user1: …".
- **No PR is required.** This is an operational task. The completion signal is the new issue number + parent closure + self-close.
- **Contributors to @-mention** on the new issue: ${authors_line}
EOF
	return 0
}

# GH#38827: jq filter that neutralises runner-capability directives inside
# inlined parent text, so a GitHub-only consolidation task is not gated on the
# parent's product prerequisites. Quotes line-start requires-* lines and
# renames the needs-secrets marker; the worker restores both in the merged spec.
_CONSOLIDATION_NEUTRALISE_JQ='gsub("(?<d>^|\\n)(?<w>[ \\t]*)(?<r>requires-(secrets|ssh|tools|loopback-health|device):)"; "\(.d)\(.w)> \(.r)") | gsub("<!-- aidevops:needs-secrets"; "<!-- quoted-parent-directive aidevops:needs-secrets")'

#######################################
# t1982: Compose a self-contained consolidation-task child issue body.
#
# Inline sources where size permits; explicitly reference omitted sources.
# Includes:
#   - Consolidation target marker (for dedup lookup)
#   - Explicit worker instructions (gh commands)
#   - Parent body verbatim
#   - Substantive comments verbatim (author + timestamp headers)
#   - Contributors cc line (@mentions)
#
# Args: parent_num repo_slug parent_title parent_body substantive_json authors_csv parent_labels
#######################################
_compose_consolidation_child_body() {
	local parent_num="$1"
	local repo_slug="$2"
	local parent_title="$3"
	local parent_body="$4"
	local substantive_json="$5"
	local authors_csv="$6"
	local parent_labels="$7"

	local authors_line="${authors_csv:-_no substantive authors detected_}"
	local parent_body_section="${parent_body:-_(parent body was empty)_}"
	# GH#38827: inlined directives must not gate this GitHub-only task.
	parent_body_section=$(printf '%s' "$parent_body_section" | jq -Rs -r "$_CONSOLIDATION_NEUTRALISE_JQ") || return 1
	substantive_json=$(printf '%s' "$substantive_json" | jq -c "map(.body |= (${_CONSOLIDATION_NEUTRALISE_JQ}))") || return 1
	if [[ ${#authors_line} -gt 4000 ]]; then
		authors_line="_Contributor list omitted (size limit): fetch parent comments and @mention every substantive author._"
	fi

	local instructions_block
	instructions_block=$(_compose_consolidation_worker_instructions \
		"$parent_num" "$repo_slug" "$authors_line" "$parent_labels")

	local packet
	packet=$(
		cat <<EOF
## Consolidation target: #${parent_num}

planning-only: this task edits GitHub issues, not repository files; parent Files Scope defects below do not apply.

**Parent issue:** #${parent_num} in \`${repo_slug}\`
**Parent title:** ${parent_title}
**Parent labels:** \`${parent_labels}\`

> Sources are inlined below unless explicitly listed as omitted. Fetch omitted references before consolidating.

${instructions_block}

## Parent body (verbatim)

${parent_body_section}

## Substantive comments (verbatim, in chronological order)

__CONSOLIDATION_COMMENTS__

---

_Dispatch packet generated by \`_dispatch_issue_consolidation()\` in \`pulse-triage.sh\` (t1982)._
EOF
	)
	# Reserve room for the signed wrapper footer. Remove whole longest comments,
	# never silently discard constraints from the middle of an inlined comment.
	# Stream large UTF-8 bodies rather than hitting execs per-argument byte limit.
	local packet_json="" parent_json=""
	packet_json=$(printf '%s' "$packet" | jq -Rs '.') || return 1
	parent_json=$(printf '%s' "$parent_body_section" | jq -Rs '.') || return 1
	printf '%s\n%s\n%s' "$packet_json" "$parent_json" "$substantive_json" | jq -rs \
		--arg num "$parent_num" --arg repo "$repo_slug" '
		def fill($comments):
			"__CONSOLIDATION_COMMENTS__" as $marker | split($marker) as $parts |
			($parts[0:-1] | join($marker)) + $comments + $parts[-1];
		def reference: "- Comment ID " + (.id | tostring) + ": " + (.url // "(fetch parent comments via API)");
		def render:
			([.kept[] | "### Comment — @" + .login + " at " + .created_at + "\n\n" + .body] | join("\n\n---\n\n")) +
			(if (.omitted | length) > 0 then "\n\n### Omitted comments — fetch before consolidating\n" +
			([.omitted[] | reference] | join("\n")) else "" end);
		.[0] as $packet | .[1] as $parent | .[2] |
		# A near-limit parent cannot coexist with instructions. Preserve it by
		# reference only in that exceptional case rather than silently slicing it.
		($packet | if length > 63000 then
			split($parent) | join("Parent body omitted (size limit): fetch issue #" + $num + " in " + $repo + " verbatim before consolidating.")
		else . end) as $bounded_packet |
		{kept: ., omitted: []} |
		until((($bounded_packet | length) + (render | length)) <= 64000 or (.kept | length) == 0;
			(.kept | max_by(.body | length)) as $largest |
			(.kept | index($largest)) as $index |
			.omitted += [$largest] | .kept |= del(.[$index])) |
		(render) as $comments |
		($bounded_packet | fill($comments)) |
		# Pathological comment counts can exceed the budget with references alone.
		if length > 64000 then
			$bounded_packet | fill("Comments omitted (reference list exceeds size limit): fetch all pages of repos/" + $repo + "/issues/" + $num + "/comments before consolidating.")
		else . end
	'
	return 0
}

#######################################
# t1982: Ensure the three GitHub labels required for the consolidation
# workflow exist on the given repo. Idempotent (uses --force).
# Called by _dispatch_issue_consolidation.
#
# Args: $1=repo_slug
#######################################
_ensure_consolidation_labels() {
	local repo_slug="$1"
	gh label create "needs-consolidation" \
		--repo "$repo_slug" \
		--description "Issue held from dispatch pending comment consolidation" \
		--color "E4007C" --force 2>/dev/null || true
	gh label create "consolidation-task" \
		--repo "$repo_slug" \
		--description "Operational task: merge parent issue body + comments into a consolidated child issue" \
		--color "C5DEF5" --force 2>/dev/null || true
	gh label create "consolidated" \
		--repo "$repo_slug" \
		--description "Issue superseded by a consolidated child" \
		--color "BFD4F2" --force 2>/dev/null || true
	# t2151: cross-runner advisory lock for consolidation dispatch. Applied by
	# `_consolidation_lock_acquire` before child issue creation; treated as an
	# active-claim signal by `dispatch-dedup-helper.sh is-assigned` so unrelated
	# dispatch paths can't sneak past during the write window.
	gh label create "consolidation-in-progress" \
		--repo "$repo_slug" \
		--description "Another runner is creating a consolidation child issue (cross-runner advisory lock)" \
		--color "CFD3D7" --force 2>/dev/null || true
	return 0
}

#######################################
# t2151: Cross-runner advisory lock — marker comment protocol.
#
# Two pulse runners on different hosts can hit the same parent issue within
# the same consolidation window. Neither sees the other's in-flight gh writes
# directly, so both pass local `_consolidation_child_exists` and both create
# a child. Production evidence: parent #19321 → #19341 (marcusquinn) +
# #19367 (alex-solovyev, 55 min later).
#
# Protocol:
#   1. acquire: apply `consolidation-in-progress` label, post a signed
#      marker comment (HTML-comment prefix + runner login + ISO timestamp),
#      wait briefly for any competitor's marker to flush, re-read comments.
#   2. tiebreak: if multiple markers are present, lexicographic actor-login
#      comparison picks the single winner. Last-writer-loses when logins are
#      identical is impossible here (GitHub logins are unique), but if the
#      same runner somehow posts twice, the older comment wins.
#   3. release: remove the label and delete our marker comment. Release
#      happens after successful child creation OR on any failure path.
#
# Why a comment marker plus a label, not just the label?
#   The label alone is not enough for tiebreaking: `gh issue edit --add-label`
#   is idempotent — after both runners apply the label, we cannot tell from
#   the label alone who "got there first". A comment with a unique marker
#   body and a runner-specific signature gives us a deterministic tiebreaker
#   that works under real concurrent-API-call conditions, and crucially
#   leaves an audit trail of every lock attempt.
#
# Why not rely on `gh issue edit` being atomic?
#   `--add-label X` is atomic at the API-call surface, but two runners calling
#   it near-simultaneously both observe their own call as "the label didn't
#   exist, now it does". GitHub doesn't return a "label was already present"
#   signal on the REST API. Hence the marker-comment protocol.
#######################################

# t2151: generate the marker comment text for a lock acquisition.
# Format: `<!-- consolidation-lock:runner=LOGIN ts=ISO8601 -->` on a single line.
# The single-line HTML-comment prefix is the stable anchor that filter regexes
# and grep-style tests can match without ambiguity.
_consolidation_lock_marker_body() {
	local self_login="$1"
	local iso_ts="$2"
	# Optional per-acquisition token: logins are shared by every pulse process
	# on a runner, so the token is what tells concurrent processes apart.
	local token="${3:-}"
	local token_part=""
	[[ -n "$token" ]] && token_part=" token=${token}"
	printf '<!-- consolidation-lock:runner=%s ts=%s%s -->\n_Cross-runner advisory lock acquired for consolidation dispatch (t2151). This comment will be removed when the lock is released._' \
		"$self_login" "$iso_ts" "$token_part"
	return 0
}

# t2151: fetch all lock marker comments on the parent. Returns a JSON array
# of {id, login, created_at} objects to stdout, sorted by created_at ascending.
# Empty array on API failure.
_consolidation_lock_markers() {
	local parent_num="$1"
	local repo_slug="$2"
	gh api "repos/${repo_slug}/issues/${parent_num}/comments" --paginate \
		--jq '[.[] | select(.body | test("^<!-- consolidation-lock:runner=[A-Za-z0-9_-]+ ts="))
			| {id: .id, body: .body, created_at: .created_at,
				runner: (.body | capture("^<!-- consolidation-lock:runner=(?<r>[A-Za-z0-9_-]+)") | .r),
				token: ((.body | capture(" token=(?<t>[A-Za-z0-9_-]+) -->") | .t) // "")}]
			| sort_by(.created_at)' 2>/dev/null || printf '[]'
	return 0
}

# t2151: determine self login — the current runner's GitHub login. Workers
# and pulse runners authenticate via `gh auth login`; the login returned by
# `gh api user` is the same one that appears in comment.user.login. Returns
# empty on failure; callers MUST treat empty as "cannot acquire lock" and
# skip dispatch rather than proceed blindly.
_consolidation_lock_self_login() {
	# Prefer an explicit override for tests.
	if [[ -n "${CONSOLIDATION_LOCK_SELF_LOGIN_OVERRIDE:-}" ]]; then
		printf '%s' "$CONSOLIDATION_LOCK_SELF_LOGIN_OVERRIDE"
		return 0
	fi
	gh api user --jq '.login' 2>/dev/null || true
	return 0
}

# t2151: determine if parent currently carries the lock label.
# Args: $1=parent_num $2=repo_slug
# Returns: 0 if label is present, 1 otherwise.
_consolidation_lock_label_present() {
	local parent_num="$1"
	local repo_slug="$2"
	local labels_csv
	labels_csv=$(gh issue view "$parent_num" --repo "$repo_slug" \
		--json labels --jq '[.labels[].name] | join(",")' 2>/dev/null) || labels_csv=""
	[[ ",${labels_csv}," == *",consolidation-in-progress,"* ]]
}

# t2151: release the lock — delete our marker comment(s) and remove the label
# if no other runner's marker is present. Safe to call even if acquire failed
# (idempotent). Never fails the caller — release best-effort.
#
# Args: $1=parent_num $2=repo_slug $3=self_login
_consolidation_lock_release() {
	local parent_num="$1"
	local repo_slug="$2"
	local self_login="$3"

	[[ -n "$parent_num" && -n "$repo_slug" ]] || return 0

	local markers_json
	markers_json=$(_consolidation_lock_markers "$parent_num" "$repo_slug")
	[[ -n "$markers_json" ]] || markers_json="[]"

	# Delete only markers of THIS acquisition: same login and same process token
	# (or a legacy tokenless marker of ours). A same-login marker carrying a
	# different token belongs to a concurrent process and must survive.
	local tok="${_CONSOLIDATION_LOCK_TOKEN:-}"
	local self_marker_ids
	self_marker_ids=$(printf '%s' "$markers_json" |
		jq -r --arg me "$self_login" --arg tok "$tok" \
			'.[] | select(.runner == $me and ((.token // "") == $tok or (.token // "") == "")) | .id' 2>/dev/null) || self_marker_ids=""
	local mid
	while IFS= read -r mid; do
		[[ -z "$mid" ]] && continue
		gh api -X DELETE "repos/${repo_slug}/issues/comments/${mid}" >/dev/null 2>&1 || true
	done <<<"$self_marker_ids"

	# If no other runner's marker remains, drop the lock label. Otherwise a
	# competing runner is still inside its own acquire/dispatch window — don't
	# clear the label out from under them.
	local other_count
	other_count=$(printf '%s' "$markers_json" |
		jq -r --arg me "$self_login" --arg tok "$tok" \
			'[.[] | select(.runner != $me or ((.token // "") != "" and .token != $tok))] | length' 2>/dev/null) || other_count=0
	[[ "$other_count" =~ ^[0-9]+$ ]] || other_count=0
	if [[ "$other_count" -eq 0 ]]; then
		gh issue edit "$parent_num" --repo "$repo_slug" \
			--remove-label "consolidation-in-progress" >/dev/null 2>&1 || true
	fi
	return 0
}

# t2151: acquire the cross-runner lock. See protocol overview above.
#
# Args: $1=parent_num $2=repo_slug
# Returns:
#   0 — lock acquired, caller MUST proceed with child creation and
#       call _consolidation_lock_release after (success or failure).
#   1 — lock held by another runner or self_login unavailable; caller
#       MUST skip dispatch.
_consolidation_lock_acquire() {
	local parent_num="$1"
	local repo_slug="$2"

	[[ -n "$parent_num" && -n "$repo_slug" ]] || return 1

	# This read precedes all lock writes, so every runner skips an unchanged
	# deterministic failure without cycling the advisory label or marker.
	_consolidation_creation_retry_allowed "$parent_num" "$repo_slug" || return 1

	local self_login
	self_login=$(_consolidation_lock_self_login)
	if [[ -z "$self_login" ]]; then
		# Cannot lock without knowing our identity — fail-closed: block
		# dispatch rather than create a duplicate. A transient `gh auth`
		# issue self-heals within one pulse cycle at zero cost.
		echo "[pulse-wrapper] Consolidation lock: gh api user failed for #${parent_num} in ${repo_slug} — skipping dispatch (fail-closed)" >>"$LOGFILE"
		return 1
	fi

	# Apply label first — cheapest signal for the fast-path competitor
	# who is about to call `_consolidation_child_exists`.
	gh issue edit "$parent_num" --repo "$repo_slug" \
		--add-label "consolidation-in-progress" >/dev/null 2>&1 || true

	# Post our marker. Embed the current ISO timestamp.
	local iso_ts
	iso_ts=$(date -u +"%Y-%m-%dT%H:%M:%SZ" 2>/dev/null) || iso_ts=""
	local marker_body
	# Per-acquisition token so two processes sharing one login do not both
	# believe they are the sole holder.
	local lock_epoch="" lock_token=""
	lock_epoch=$(date +%s 2>/dev/null) || lock_epoch=0
	lock_token="p$$-${RANDOM}${RANDOM}-${lock_epoch}"
	_CONSOLIDATION_LOCK_TOKEN="$lock_token"
	marker_body=$(_consolidation_lock_marker_body "$self_login" "$iso_ts" "$lock_token")
	gh_issue_comment "$parent_num" --repo "$repo_slug" \
		--body "$marker_body" >/dev/null 2>&1 || {
		# Comment post failed — can't tiebreak without our marker being
		# visible. Roll back by clearing the label and skip dispatch.
		gh issue edit "$parent_num" --repo "$repo_slug" \
			--remove-label "consolidation-in-progress" >/dev/null 2>&1 || true
		echo "[pulse-wrapper] Consolidation lock: marker comment post failed for #${parent_num} in ${repo_slug} — rolled back label, skipping dispatch" >>"$LOGFILE"
		return 1
	}

	# Give any concurrent competitor a short window to flush their marker.
	# `sleep 0` on tiebreak_wait=0 is a no-op — used by unit tests.
	local wait_sec="${CONSOLIDATION_LOCK_TIEBREAK_WAIT_SEC:-2}"
	[[ "$wait_sec" =~ ^[0-9]+$ ]] || wait_sec=2
	if [[ "$wait_sec" -gt 0 ]]; then
		sleep "$wait_sec" 2>/dev/null || true
	fi

	# Re-read markers and tiebreak.
	local markers_json
	markers_json=$(_consolidation_lock_markers "$parent_num" "$repo_slug")
	[[ -n "$markers_json" ]] || markers_json="[]"

	# Holder key = login/token. A tokenless marker of our own login is a legacy
	# marker of ours; tokenless markers of other logins are legacy competitors
	# keyed by login alone. Same-login concurrent processes differ by token.
	local holders_json
	holders_json=$(printf '%s' "$markers_json" |
		jq -c --arg me "$self_login" --arg tok "$lock_token" \
			'[.[] | if ((.token // "") == "" and .runner == $me) then ($me + "/" + $tok) else (.runner + "/" + (.token // "")) end] | unique' 2>/dev/null) || holders_json="[]"
	local self_key="${self_login}/${lock_token}"
	local distinct_holders
	distinct_holders=$(printf '%s' "$holders_json" | jq -r 'length' 2>/dev/null) || distinct_holders=0
	[[ "$distinct_holders" =~ ^[0-9]+$ ]] || distinct_holders=0

	if [[ "$distinct_holders" -le 1 ]]; then
		# No competing holder — we own the lock.
		echo "[pulse-wrapper] Consolidation lock: acquired by ${self_login} on #${parent_num} in ${repo_slug}" >>"$LOGFILE"
		return 0
	fi

	# Tiebreak: lexicographically lowest holder key wins. Deterministic without
	# relying on clock skew between runners or processes.
	local winner_key
	winner_key=$(printf '%s' "$holders_json" | jq -r '.[0]' 2>/dev/null) || winner_key=""

	if [[ "$winner_key" == "$self_key" ]]; then
		echo "[pulse-wrapper] Consolidation lock: won tiebreaker on #${parent_num} in ${repo_slug} (self=${self_key}, competitors=$(printf '%s' "$holders_json" | jq -r 'join(",")' 2>/dev/null))" >>"$LOGFILE"
		return 0
	fi

	# We lost. Release our marker but leave the label (winner still needs it).
	echo "[pulse-wrapper] Consolidation lock: lost tiebreaker on #${parent_num} in ${repo_slug} (self=${self_key}, winner=${winner_key}) — rolling back our marker" >>"$LOGFILE"
	local self_marker_ids
	self_marker_ids=$(printf '%s' "$markers_json" |
		jq -r --arg me "$self_login" --arg tok "$lock_token" \
			'.[] | select(.runner == $me and ((.token // "") == $tok or (.token // "") == "")) | .id' 2>/dev/null) || self_marker_ids=""
	local mid
	while IFS= read -r mid; do
		[[ -z "$mid" ]] && continue
		gh api -X DELETE "repos/${repo_slug}/issues/comments/${mid}" >/dev/null 2>&1 || true
	done <<<"$self_marker_ids"
	return 1
}

_consolidation_creation_retry_allowed() {
	local parent_num="$1"
	local repo_slug="$2"
	local body="" comments="" content="" digest=""
	body=$(gh issue view "$parent_num" --repo "$repo_slug" --json body --jq '.body // ""' 2>/dev/null) || return 1
	comments=$(gh api "repos/${repo_slug}/issues/${parent_num}/comments" --paginate 2>/dev/null) || return 1
	# Exclude our own lock/failure receipts, including their wrapper footers.
	content=$(printf '%s' "$comments" | jq -sc '
		add | map(select((.body // "" | test("^<!-- consolidation-lock:|^<!-- consolidation-create-failure:")) | not))') || return 1
	# Routine bot/ops chatter must not restart the same deterministic failure.
	# Hash exactly the substantive sources used by the packet composer.
	content=$(_consolidation_filter_substantive_comments "$content") || return 1
	content=$(printf '%s' "$content" | jq -c 'map({id, body}) | sort_by(.id)') || return 1
	digest=$(printf '%s\n%s' "$body" "$content" | shasum -a 256) || return 1
	_CONSOLIDATION_SOURCE_FINGERPRINT="${digest%% *}"
	if printf '%s' "$comments" | jq -se --arg marker "<!-- consolidation-create-failure:${_CONSOLIDATION_SOURCE_FINGERPRINT} -->" \
		'add | any(.[]; (.body // "" | startswith($marker)))' >/dev/null; then
		return 1
	fi
	return 0
}

#######################################
# t1982: File the consolidation child issue via a temp body file (avoids
# argv length limits on long parent bodies with many comments).
# Prints the child issue number to stdout on success, empty on failure.
# Called by _dispatch_issue_consolidation.
#
# Args: $1=repo_slug $2=issue_number $3=child_body
#######################################
_create_consolidation_child_issue() {
	local repo_slug="$1"
	local issue_number="$2"
	local child_body="$3"

	local body_file
	body_file=$(mktemp -t consolidation-child.XXXXXX) || {
		echo "[pulse-wrapper] ERROR: mktemp failed for consolidation child body (#${issue_number})" >>"$LOGFILE"
		return 1
	}
	printf '%s\n' "$child_body" >"$body_file"

	local child_url error_file error_line failure_kind=""
	error_file="${body_file}.stderr"
	# t2115: Use gh_create_issue wrapper for origin label + signature auto-append.
	# origin:worker is kept in --label for explicitness (wrapper deduplicates).
	child_url=$(gh_create_issue --repo "$repo_slug" \
		--title "consolidation-task: merge thread on #${issue_number} into single spec" \
		--label "consolidation-task,auto-dispatch,origin:worker,tier:standard" \
		--body-file "$body_file" 2>"$error_file") || child_url=""
	# Log only an allowlisted diagnostic from the first line, never arbitrary
	# provider text that may contain tokens, private URLs or terminal escapes.
	# Classify from every captured stderr line: a warning may precede the refusal.
	error_line=$(LC_ALL=C tr '[:upper:]' '[:lower:]' <"$error_file" || true)
	case "$error_line" in
	*"body is too long"* | *"body is too large"* | *"maximum is 65536"*) failure_kind="body is too long" ;;
	*"validation failed"* | *"validation error"* | *"http 422"*) failure_kind="validation error" ;;
	*"auto-dispatch issue not created"*) failure_kind="local dispatch-scope refusal" ;;
	esac
	if [[ -z "$child_url" ]]; then
		printf '[pulse-wrapper] ERROR: consolidation child creation failed for #%s: %s\n' \
			"$issue_number" "${failure_kind:-creation request failed (provider detail redacted)}" >>"$LOGFILE"
		if [[ -n "$failure_kind" && -n "${_CONSOLIDATION_SOURCE_FINGERPRINT:-}" ]]; then
			local marker="<!-- consolidation-create-failure:${_CONSOLIDATION_SOURCE_FINGERPRINT} -->"
			_gh_idempotent_comment "$issue_number" "$repo_slug" "$marker" \
				"${marker}
<!-- aidevops:ops -->
Consolidation child creation stopped: ${failure_kind}. Automatic retry resumes only after the parent body or source comments change." >/dev/null || true
		fi
	fi
	rm -f "$body_file" "$error_file"

	# gh issue create prints the URL on success; extract the number.
	if [[ -n "$child_url" ]]; then
		printf '%s' "${child_url##*/}"
	fi
	return 0
}

#######################################
# t1982: Flag parent issue with needs-consolidation label and post the
# idempotent pointer comment linking to the newly created child issue.
# Called by _dispatch_issue_consolidation after successful child creation.
#
# Args: $1=issue_number $2=repo_slug $3=child_num $4=authors_csv
#######################################
_post_consolidation_dispatch_comment() {
	local issue_number="$1"
	local repo_slug="$2"
	local child_num="$3"
	local authors_csv="$4"

	gh issue edit "$issue_number" --repo "$repo_slug" \
		--add-label "needs-consolidation" 2>/dev/null || true

	local parent_comment_body="## Issue Consolidation Dispatched

A consolidation task has been filed as **#${child_num}**. It contains this issue body and substantive comments inline where size permits, with explicit references for omitted sources, plus instructions for a worker to produce a merged spec, file it as a new issue, @mention all contributors, and close this issue as superseded.

**What happens next:**

1. A worker picks up #${child_num} on the next pulse cycle
2. It files a new consolidated issue with the merged spec
3. It comments \"Superseded by #NNN\" here, applies the \`consolidated\` label, and closes this issue
4. Contributors (${authors_csv:-_none detected_}) are @-mentioned on the new issue

_Automated by \`_dispatch_issue_consolidation()\` in \`pulse-triage.sh\` (t1982)_"

	_gh_idempotent_comment "$issue_number" "$repo_slug" \
		"## Issue Consolidation Dispatched" "$parent_comment_body"
	return 0
}

#######################################
# t2151: Clear stale `consolidation-in-progress` lock labels whose oldest
# lock-marker comment is older than CONSOLIDATION_LOCK_TTL_HOURS. Covers
# the case where the runner that acquired the lock crashed or lost network
# between `_consolidation_lock_acquire` and `_consolidation_lock_release`,
# leaving the lock wedged.
#
# Called from _backfill_stale_consolidation_labels so every pulse cycle
# sweeps all pulse-enabled repos for stuck locks at zero marginal cost.
#
# Args: $1=repo_slug, $2=issue_number
# Returns: 0 if lock was cleared, 1 if lock was fresh (no action taken).
# Side effect: emits a log line when clearing.
#######################################
_consolidation_ttl_sweep_one() {
	local slug="$1"
	local num="$2"
	local ttl_hours="${CONSOLIDATION_LOCK_TTL_HOURS:-6}"
	[[ "$ttl_hours" =~ ^[0-9]+$ ]] || ttl_hours=6

	# Get the oldest lock-marker timestamp.
	local markers_json
	markers_json=$(_consolidation_lock_markers "$num" "$slug")
	[[ -n "$markers_json" ]] || markers_json="[]"

	local oldest_iso
	oldest_iso=$(printf '%s' "$markers_json" |
		jq -r '.[0].created_at // empty' 2>/dev/null) || oldest_iso=""

	if [[ -z "$oldest_iso" ]]; then
		# Label present but no marker comment — orphaned from a previous
		# deploy or manual edit. Clear it as well (nothing to tiebreak).
		gh issue edit "$num" --repo "$slug" \
			--remove-label "consolidation-in-progress" >/dev/null 2>&1 || true
		echo "[pulse-wrapper] Consolidation lock TTL sweep: cleared orphan (no marker) on #${num} in ${slug}" >>"$LOGFILE"
		return 0
	fi

	# Compute oldest-epoch. Prefer GNU date -d; fall back to BSD date -j.
	local oldest_epoch=""
	oldest_epoch=$(date -u -d "$oldest_iso" +'%s' 2>/dev/null) || oldest_epoch=""
	if [[ -z "$oldest_epoch" ]]; then
		oldest_epoch=$(TZ=UTC date -j -f '%Y-%m-%dT%H:%M:%SZ' "$oldest_iso" +'%s' 2>/dev/null) || oldest_epoch=""
	fi
	# If date parsing fails entirely, fall-open (treat as fresh). A real
	# stuck lock will trip on the NEXT pulse cycle once the comment-ISO
	# parser recovers — preferable to false-clearing an in-flight lock.
	[[ -n "$oldest_epoch" ]] || return 1

	local now_epoch
	now_epoch=$(date -u +'%s' 2>/dev/null) || now_epoch=0
	local age_seconds=$((now_epoch - oldest_epoch))
	local ttl_seconds=$((ttl_hours * 3600))

	if [[ "$age_seconds" -lt "$ttl_seconds" ]]; then
		return 1
	fi

	# Lock is stale — clear the label and delete ALL markers (nobody is
	# coming back for them; the next dispatcher starts from scratch).
	gh issue edit "$num" --repo "$slug" \
		--remove-label "consolidation-in-progress" >/dev/null 2>&1 || true
	local mid
	while IFS= read -r mid; do
		[[ -z "$mid" ]] && continue
		gh api -X DELETE "repos/${slug}/issues/comments/${mid}" >/dev/null 2>&1 || true
	done < <(printf '%s' "$markers_json" | jq -r '.[].id' 2>/dev/null)

	echo "[pulse-wrapper] Consolidation lock TTL sweep: cleared stale lock on #${num} in ${slug} (age=${age_seconds}s, ttl=${ttl_seconds}s)" >>"$LOGFILE"
	return 0
}

#######################################
# t1982/t2151: Backfill pass for stuck needs-consolidation issues.
#
# The re-evaluation pass (_reevaluate_consolidation_labels) only *clears*
# stale labels when the comment filter no longer triggers. Issues flagged
# before this fix landed never got a consolidation-task child created,
# because the old _dispatch_issue_consolidation() just labelled and
# returned. Those issues sit forever behind the needs-* dispatch filter.
#
# This pass sweeps every open needs-consolidation issue without a linked
# consolidation-task child and dispatches one retroactively.
#
# t2151: Also sweeps every open `consolidation-in-progress` issue and
# clears the lock label when the oldest lock-marker comment is older than
# CONSOLIDATION_LOCK_TTL_HOURS (default 6h). Closes the "runner crashed
# mid-dispatch" failure mode in which the lock would otherwise sit wedged
# until a human notices.
#
# Runs every pulse cycle alongside _reevaluate_consolidation_labels.
# Cheap: one gh issue list per repo + one child-exists lookup per labelled
# issue, then dispatch only for those missing a child.
#######################################
_backfill_consolidation_locks_for_repo() {
	local slug="$1" locked_issues_json='[]' locked_num=""
	# The caller's total_locks_expired is dynamically scoped (Bash 3.2).
	_pte_label_phase_needed "$slug" 1 || return 0
	locked_issues_json=$(gh_issue_list --repo "$slug" --state open \
		--label "consolidation-in-progress" \
		--json number --limit 50 2>/dev/null) || return 1
	while IFS= read -r locked_num; do
		[[ "$locked_num" =~ ^[0-9]+$ ]] || continue
		_pte_label_issue_start "$slug" 1 "$locked_num" || {
			[[ "$?" -eq 1 ]] && continue
			return 1
		}
		_pte_rest_core_deferrable_allows_next "consolidation_lock_issue:${slug}#${locked_num}" || return 1
		if _consolidation_ttl_sweep_one "$slug" "$locked_num"; then
			total_locks_expired=$((total_locks_expired + 1))
		fi
	done < <(printf '%s' "$locked_issues_json" | jq -r 'sort_by(.number) | .[]?.number // ""' 2>/dev/null)
	return 0
}

_backfill_stale_consolidation_labels() {
	local repos_json="$REPOS_JSON"
	[[ -f "$repos_json" ]] || return 0

	local total_backfilled=0 total_cleared_stale=0 total_locks_expired=0
	local maintenance_flag="" pulse_flag="" rest_deferred=0
	while IFS='|' read -r slug rpath maintenance_flag pulse_flag; do
		[[ -n "$slug" ]] || continue
		_pte_label_issue_start "$slug" 0 0 || { [[ "$?" -eq 1 ]] || return 1; }
		if ! declare -F repo_allows_pulse_write_actions >/dev/null 2>&1 \
			|| ! repo_allows_pulse_write_actions "$slug"; then
			continue
		fi
		if ! _pte_rest_core_deferrable_allows_next "consolidation_backfill_repo:${slug}"; then
			rest_deferred=1
			break
		fi

		# t2151: TTL sweep for stuck `consolidation-in-progress` labels.
		# Separate query from needs-consolidation because a lock can be held
		# on a parent that already has both labels (lock was acquired before
		# needs-consolidation was applied) or only the lock (acquire path
		# where child creation failed after lock but before flag-parent).
		if ! _backfill_consolidation_locks_for_repo "$slug"; then
			rest_deferred=1
			break
		fi
		[[ "$maintenance_flag" == "false" || "$pulse_flag" != "true" ]] && continue
		if ! _pte_rest_core_deferrable_allows_next "consolidation_backfill_scan:${slug}"; then
			rest_deferred=1
			break
		fi

		local issues_json
		issues_json=$(gh_issue_list --repo "$slug" --state open \
			--label "needs-consolidation" \
			--json number,labels --limit 50 2>/dev/null) || { rest_deferred=1; break; }

		while IFS='|' read -r num labels_csv; do
			[[ "$num" =~ ^[0-9]+$ ]] || continue
			_pte_label_issue_start "$slug" 2 "$num" || { [[ "$?" -eq 1 ]] && continue; return 1; }
			if ! _pte_rest_core_deferrable_allows_next "consolidation_backfill_issue:${slug}#${num}"; then
				rest_deferred=1
				break
			fi

			# t2144 (A3): Defense in depth — skip and auto-clear if the
			# parent already carries `consolidated`. _issue_needs_consolidation
			# short-circuits on this label (line ~263), but that function
			# won't clean up the stale `needs-consolidation` label if both
			# are present; do it here explicitly.
			if [[ ",${labels_csv}," == *",consolidated,"* ]]; then
				gh issue edit "$num" --repo "$slug" \
					--remove-label "needs-consolidation" >/dev/null 2>&1 || true
				total_cleared_stale=$((total_cleared_stale + 1))
				continue
			fi

			# t2144 (A2): Unify the dispatch guard. Prior to this, backfill
			# ran a bare label-lookup + open-child-exists check and dispatched
			# on anything that passed, bypassing the filter that
			# _issue_needs_consolidation enforces on the main pre-dispatch
			# path. The delegation here:
			#   - auto-clears the label when the filter no longer triggers
			#     (via the was_already_labeled branch inside the helper)
			#   - short-circuits on an open or recently-closed child via
			#     _consolidation_child_exists (now grace-windowed, A4)
			#   - short-circuits on the `consolidated` label
			# Net effect: backfill only dispatches when dispatch is actually
			# warranted under the current filter, eliminating the cascade.
			if ! _issue_needs_consolidation "$num" "$slug"; then
				continue
			fi
			if _dispatch_issue_consolidation "$num" "$slug" "$rpath"; then
				total_backfilled=$((total_backfilled + 1))
			fi
		done < <(printf '%s' "$issues_json" | jq -r 'sort_by(.number) | .[] | "\(.number)|\([.labels[].name] | join(","))"' 2>/dev/null)
		[[ "$rest_deferred" -eq 0 ]] || break
	done < <(_pte_label_repos "$(jq -r '.initialized_repos[] | select((.local_only // false) == false and .slug != "") | "\(.slug)|\(.path // "")|\(if .maintenance == false then false else true end)|\(.pulse // false)"' "$repos_json" 2>/dev/null)")

	if [[ "$total_backfilled" -gt 0 ]]; then
		echo "[pulse-wrapper] Consolidation backfill: dispatched ${total_backfilled} stale consolidation child issue(s)" >>"$LOGFILE"
	fi
	if [[ "$total_cleared_stale" -gt 0 ]]; then
		echo "[pulse-wrapper] Consolidation backfill: cleared ${total_cleared_stale} stale needs-consolidation label(s) on already-consolidated parents (t2144)" >>"$LOGFILE"
	fi
	if [[ "$total_locks_expired" -gt 0 ]]; then
		echo "[pulse-wrapper] Consolidation backfill: cleared ${total_locks_expired} stale consolidation-in-progress lock(s) (t2151 TTL)" >>"$LOGFILE"
	fi
	_pte_label_pass_finished "$rest_deferred" || return $?
	return 0
}

#######################################
# t3050: Post the one-shot skip-marker comment + log line for an aborted
# consolidation pre-flight check. Keeps the per-gate emit logic out of the
# orchestrator so each gate stays a 4-5 line clause and the orchestrator
# stays under the 100-line function-complexity threshold.
#
# Args:
#   $1 - issue_number
#   $2 - repo_slug (owner/repo)
#   $3 - reason (one-line human description appended to skip marker)
#   $4 - log_tag (short token included in the log line for grep)
#
# Returns: 0 (always — caller treats this as the "skip" signal).
#######################################
_consolidation_emit_skip() {
	local issue_number="$1"
	local repo_slug="$2"
	local reason="$3"
	local log_tag="$4"
	local marker="<!-- consolidation-skipped -->"
	_gh_idempotent_comment "$issue_number" "$repo_slug" "$marker" \
		"${marker}
Skipping consolidation — ${reason}"
	echo "[pulse-wrapper] Consolidation pre-flight: #${issue_number} in ${repo_slug} — ${log_tag} → skip (t3050)" >>"$LOGFILE"
	return 0
}

#######################################
# t3050: Scan a parent issue body for #NNN refs and count which ones are
# merged PRs. Echoes "<merged> <total> <merged_list>" on stdout (the
# merged_list is a comma-separated string of #NNN refs, may be empty).
#
# Self-references to the parent issue are excluded so the parent's own
# number doesn't get counted against itself.
#
# Args:
#   $1 - self_num (parent issue number, excluded from refs)
#   $2 - repo_slug (owner/repo)
#   $3 - parent_body (raw text)
#
# Returns: 0 always. Caller parses stdout via awk/cut.
#######################################
_consolidation_count_merged_children() {
	local self_num="$1"
	local repo_slug="$2"
	local parent_body="$3"
	local refs ref merged_at total=0 merged=0 list=""
	refs=$(printf '%s' "$parent_body" \
		| grep -oE '#[0-9]+' \
		| grep -oE '[0-9]+' \
		| grep -v "^${self_num}$" \
		| sort -un 2>/dev/null) || refs=""
	if [[ -z "$refs" ]]; then
		printf '0 0 \n'
		return 0
	fi
	while IFS= read -r ref; do
		[[ -n "$ref" ]] || continue
		total=$((total + 1))
		merged_at=$(gh api "repos/${repo_slug}/pulls/${ref}" \
			--jq '.merged_at // ""' 2>/dev/null) || merged_at=""
		if [[ -n "$merged_at" ]]; then
			merged=$((merged + 1))
			if [[ -z "$list" ]]; then
				list="#${ref}"
			else
				list="${list}, #${ref}"
			fi
		fi
	done <<<"$refs"
	printf '%s %s %s\n' "$merged" "$total" "$list"
	return 0
}

#######################################
# GH#33306: load the GH#33071 reopen-aware merge filter on demand.
# dispatch-dedup-pr.sh is normally sourced only by dispatch-dedup-helper.sh.
# Returns: 0 when _ddpr_first_merge_after_reopen is available, 1 otherwise
#######################################
_consolidation_load_reopen_helper() {
	local lib_dir="${BASH_SOURCE[0]%/*}"
	declare -F _ddpr_first_merge_after_reopen >/dev/null 2>&1 && return 0
	[[ "$lib_dir" == "${BASH_SOURCE[0]}" ]] && lib_dir="."
	[[ -f "${lib_dir}/dispatch-dedup-pr.sh" ]] || return 1
	# shellcheck source=dispatch-dedup-pr.sh
	source "${lib_dir}/dispatch-dedup-pr.sh" || return 1
	declare -F _ddpr_first_merge_after_reopen >/dev/null 2>&1 || return 1
	return 0
}

#######################################
# GH#39503: load the large-file gate library on demand (it owns the measured
# resolved-debt close). Returns 0 when the close function is available.
#######################################
_consolidation_load_large_file_gate() {
	local lib_dir="${BASH_SOURCE[0]%/*}"
	declare -F _large_file_gate_close_resolved_debt_issues >/dev/null 2>&1 && return 0
	[[ "$lib_dir" == "${BASH_SOURCE[0]}" ]] && lib_dir="."
	[[ -f "${lib_dir}/pulse-dispatch-large-file-gate.sh" ]] || return 1
	# shellcheck source=pulse-dispatch-large-file-gate.sh
	source "${lib_dir}/pulse-dispatch-large-file-gate.sh" || return 1
	declare -F _large_file_gate_close_resolved_debt_issues >/dev/null 2>&1 || return 1
	return 0
}

#######################################
# GH#39503: close a generated file-size-debt issue whose cited file is measured
# below threshold on the remote default branch, before any consolidation lock.
# Args: issue_number repo_slug labels_csv body
# Returns: 0 when closed (skip), 1 otherwise (fail open on any error).
#######################################
_consolidation_skip_for_resolved_file_size_debt() {
	local issue_number="$1" repo_slug="$2" labels="$3" body="$4"
	printf ',%s,' "$labels" | grep -F ",file-size-debt," >/dev/null || return 1
	[[ "$body" == *"generator=large-file-simplification-gate cited_file="* ]] || return 1
	_consolidation_load_large_file_gate || return 1
	_large_file_gate_close_resolved_debt_issues "$issue_number" "$repo_slug" "$body" || return 1
	echo "[pulse-wrapper] _consolidation_skip_if_resolved: file-size debt #${issue_number} ${repo_slug} measured below threshold on remote default branch — closed (GH#39503)" >>"$LOGFILE"
	return 0
}

# Gate 3: a structural closing PR only resolves the current lifecycle if it
# merged after the latest reopen. Keep the timeline lookup in dispatch-dedup-pr.
_consolidation_skip_for_closing_pr() {
	local issue_number="$1" repo_slug="$2" parent_json="$3"
	local closing_pr="" closing_pr_merged_at="" merged_json="[]" blocking_pr="" reopen_rc=0
	while IFS= read -r closing_pr; do
		[[ "$closing_pr" =~ ^[0-9]+$ ]] || continue
		closing_pr_merged_at=$(gh api "repos/${repo_slug}/pulls/${closing_pr}" \
			--jq '.merged_at // empty' 2>/dev/null) || closing_pr_merged_at=""
		if [[ -n "$closing_pr_merged_at" ]]; then
			merged_json=$(printf '%s' "$merged_json" | jq -c --argjson n "$closing_pr" \
				--arg m "$closing_pr_merged_at" '. + [{number: $n, mergedAt: $m}]' 2>/dev/null) || merged_json="[]"
		fi
	done < <(printf '%s' "$parent_json" | jq -r '.closedByPullRequestsReferences[]?.number' 2>/dev/null)
	[[ "$merged_json" != "[]" ]] || return 1
	if _consolidation_load_reopen_helper; then
		blocking_pr=$(_ddpr_first_merge_after_reopen "$issue_number" "$repo_slug" "$merged_json") || reopen_rc=$?
	else
		reopen_rc=1
	fi
	if [[ "$reopen_rc" -ne 0 ]]; then
		echo "[pulse-wrapper] _consolidation_skip_if_resolved: reopen lookup failed rc=${reopen_rc} #${issue_number} ${repo_slug} — failing open (GH#33322)" >>"$LOGFILE"
		return 1
	fi
	if [[ -z "$blocking_pr" ]]; then
		echo "[pulse-wrapper] _consolidation_skip_if_resolved: merged closing PR(s) predate latest reopen of #${issue_number} ${repo_slug} — proceeding (GH#33322)" >>"$LOGFILE"
		return 1
	fi
	_consolidation_emit_skip "$issue_number" "$repo_slug" \
		"parent already resolved by structurally linked merged PR #${blocking_pr}." \
		"merged closing PR #${blocking_pr}"
	return 0
}

#######################################
# t3050: Pre-flight gate for _dispatch_issue_consolidation. Aborts when the
# parent issue's work is already resolved, BEFORE any cross-runner lock is
# acquired or child created.
#
# Five abort conditions (cheapest-first):
#   1. Parent has `dispatch-blocked:committed-to-main` label (t2955 cache).
#   2. Parent carries terminal completion labels.
#   3. Parent has a structurally linked merged closing PR.
#   4. Parent is CLOSED with stateReason=NOT_PLANNED.
#   5. ≥80% of #NNN refs in the parent body are merged PRs.
#
# Each abort path posts an idempotent <!-- consolidation-skipped --> marker
# via _consolidation_emit_skip. Fail-open: API errors return 1 (proceed).
#
# Args:
#   $1 - issue_number
#   $2 - repo_slug (owner/repo)
#
# Returns:
#   0 — skip: caller MUST abort consolidation for this parent.
#   1 — proceed: no resolved-parent condition detected.
#######################################
_consolidation_skip_if_resolved() {
	local issue_number="$1"
	local repo_slug="$2"
	# t2863: init all multi-var locals at declaration time so set -u is safe.
	local parent_json="" state="" reason="" labels="" body=""
	local counts="" merged="" total="" list="" pct=""
	parent_json=$(gh issue view "$issue_number" --repo "$repo_slug" \
		--json state,stateReason,labels,body,closedByPullRequestsReferences 2>/dev/null) || parent_json=""
	if [[ -z "$parent_json" ]]; then
		echo "[pulse-wrapper] _consolidation_skip_if_resolved: API error #${issue_number} ${repo_slug} — failing open (t3050)" >>"$LOGFILE"
		return 1
	fi
	state=$(printf '%s' "$parent_json" | jq -r '.state // "OPEN"' 2>/dev/null) || state="OPEN"
	reason=$(printf '%s' "$parent_json" | jq -r '.stateReason // ""' 2>/dev/null) || reason=""
	labels=$(printf '%s' "$parent_json" | jq -r '[.labels[].name] | join(",")' 2>/dev/null) || labels=""
	body=$(printf '%s' "$parent_json" | jq -r '.body // ""' 2>/dev/null) || body=""
	# Gate 1: dispatch-blocked:committed-to-main label (t2955 cache).
	if printf ',%s,' "$labels" | grep -F ",dispatch-blocked:committed-to-main," >/dev/null; then
		_consolidation_emit_skip "$issue_number" "$repo_slug" \
			"parent work already committed to main (t2955 cache label)." \
			"dispatch-blocked:committed-to-main"
		return 0
	fi
	# Gate 2: completion labels survive accidental reopen/normalization paths and
	# are sufficient to prevent a solved issue becoming a consolidation task.
	if printf ',%s,' "$labels" | grep -E ',(status:done|solved:[^,]+),' >/dev/null; then
		_consolidation_emit_skip "$issue_number" "$repo_slug" \
			"parent carries terminal completion evidence." \
			"terminal completion label"
		return 0
	fi
	# Gate 2b (GH#39503): measured-resolved file-size debt (open issues only).
	if [[ "$state" != "CLOSED" ]] &&
		_consolidation_skip_for_resolved_file_size_debt "$issue_number" "$repo_slug" "$labels" "$body"; then
		return 0
	fi
	# Gate 3: GitHub retains structural closing links across reopen cycles.
	_consolidation_skip_for_closing_pr "$issue_number" "$repo_slug" "$parent_json" && return 0
	# Gate 4: CLOSED with stateReason=NOT_PLANNED.
	if [[ "$state" == "CLOSED" && "$reason" == "NOT_PLANNED" ]]; then
		_consolidation_emit_skip "$issue_number" "$repo_slug" \
			"parent closed as not_planned. If consolidation is genuinely needed, reopen the parent or file a fresh issue." \
			"CLOSED/NOT_PLANNED"
		return 0
	fi
	# Gate 5: ≥80% of #NNN refs in body are merged PRs.
	counts=$(_consolidation_count_merged_children "$issue_number" "$repo_slug" "$body")
	merged=$(printf '%s' "$counts" | awk '{print $1}')
	total=$(printf '%s' "$counts" | awk '{print $2}')
	list=$(printf '%s' "$counts" | cut -d' ' -f3-)
	if [[ "$total" -gt 0 ]]; then
		pct=$(( merged * 100 / total ))
		if [[ "$pct" -ge 80 ]]; then
			_consolidation_emit_skip "$issue_number" "$repo_slug" \
				"${merged} of ${total} child issues resolved via merged PRs (${list})." \
				"${merged}/${total} child PRs merged"
			return 0
		fi
	fi
	return 1
}
