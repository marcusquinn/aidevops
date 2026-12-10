#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
# =============================================================================
# Shared Phase Table & Gate Helpers (GH#42496 / t19658)
# =============================================================================
# Parses Markdown phase tables (e.g., `| # | Scope | Gate |`) inside `## Phases`
# or `## Children` sections, resolves inline and lead-in child references,
# evaluates per-phase DAG dependency gates vs human/start gates, and updates
# table rows with newly filed child issue references.
#
# Sourced by shared-phase-filing.sh and parent-status-helper.sh.
# =============================================================================

[[ -n "${_SHARED_PHASE_TABLE_LOADED:-}" ]] && return 0
_SHARED_PHASE_TABLE_LOADED=1

# Shared POSIX awk helpers used by both table parsing and child-ref backfill.
readonly _PHASE_TABLE_AWK_COMMON='
function trim(s) {
	sub(/^[[:space:]]+/, "", s)
	sub(/[[:space:]]+$/, "", s)
	return s
}
function norm_id(raw,    s) {
	s = trim(raw)
	gsub(/\*\*/, "", s)
	gsub(/\140/, "", s)
	s = trim(s)
	sub(/^[Pp]hase[[:space:]]+/, "", s)
	sub(/^[Ss]tep[[:space:]]+/, "", s)
	s = tolower(trim(s))
	if (s ~ /^[0-9]+[a-z]?$/) return s
	return ""
}
function is_sep_row(line) {
	return (line ~ /^[[:space:]]*\|([[:space:]]*:?-{2,}:?[[:space:]]*\|)+[[:space:]]*$/)
}
function split_row(line, out,    work, pre, mid, n, i) {
	work = trim(line)
	sub(/^\|/, "", work)
	sub(/\|$/, "", work)
	gsub(/\\\|/, "\034", work)
	while (match(work, /\140[^\140]*\|[^\140]*\140/)) {
		pre = substr(work, 1, RSTART - 1)
		mid = substr(work, RSTART, RLENGTH)
		gsub(/\|/, "\034", mid)
		work = pre mid substr(work, RSTART + RLENGTH)
	}
	n = split(work, out, "|")
	for (i = 1; i <= n; i++) {
		gsub(/\034/, "|", out[i])
		out[i] = trim(out[i])
	}
	return n
}
'

readonly _PHASE_TABLE_AWK_PARSE_HELPERS='
function extract_trailing_ref(cell,    tmp, ref) {
	tmp = trim(cell)
	sub(/\]\([^)]*\)[[:space:]]*$/, "]", tmp)
	if (match(tmp, /#[0-9]+\]?[[:space:]]*$/)) {
		ref = substr(tmp, RSTART + 1, RLENGTH - 1)
		sub(/[^0-9].*$/, "", ref)
		return ref
	}
	return ""
}
function extract_first_ref(cell,    ref) {
	if (match(cell, /#[0-9]+/)) return substr(cell, RSTART + 1, RLENGTH - 1)
	return ""
}
function scan_lead_refs(line,    rest, prefix, pid, num) {
	rest = line
	while (match(rest, /(^|[^[:alnum:]_#-])[0-9]+[a-z]?[[:space:]]*([:—–-][[:space:]]*|\([[:space:]]*)?#[0-9]+/)) {
		prefix = substr(rest, RSTART, RLENGTH)
		rest = substr(rest, RSTART + RLENGTH)
		sub(/^[^0-9]*/, "", prefix)
		pid = prefix; sub(/[^0-9a-zA-Z].*$/, "", pid); pid = tolower(pid)
		num = prefix; sub(/^.*#/, "", num)
		if (pid ~ /^[0-9]+[a-z]?$/ && num ~ /^[0-9]+$/ && !(pid in lead_ref)) lead_ref[pid] = num
	}
	rest = line
	while (match(rest, /#[0-9]+[[:space:]]*([—–:-]|--)[[:space:]]*([Pp]hase[[:space:]]+)?[0-9]+[a-z]?([^[:alnum:]_]|$)/)) {
		prefix = substr(rest, RSTART, RLENGTH)
		rest = substr(rest, RSTART + RLENGTH)
		num = prefix; sub(/^#/, "", num); sub(/[^0-9].*$/, "", num)
		pid = prefix; sub(/^#[0-9]+[[:space:]]*([—–:-]|--)[[:space:]]*([Pp]hase[[:space:]]+)?/, "", pid)
		sub(/[^0-9a-zA-Z].*$/, "", pid); pid = tolower(pid)
		if (pid ~ /^[0-9]+[a-z]?$/ && num ~ /^[0-9]+$/ && !(pid in lead_ref)) lead_ref[pid] = num
	}
}
function emit_table_rows(    r, pid, cref, marker, gate_deps, lg, nt, toks, t, tk, tk_id) {
	for (r = 1; r <= row_count; r++) {
		pid = row_id[r]
		cref = (row_child[r] != "") ? row_child[r] : ((pid in lead_ref) ? lead_ref[pid] : "")
		marker = "auto-fire"; gate_deps = ""
		if (row_req_dec[r] == 1) {
			marker = "requires-decision"
		} else if (row_gate[r] != "") {
			lg = tolower(trim(row_gate[r]))
			if (lg != "none" && lg != "-" && lg != "—" && lg != "–" && lg != "n/a" && lg != "ready" && lg != "unblocked") {
				nt = split(row_gate[r], toks, /[,;+]/)
				for (t = 1; t <= nt; t++) {
					tk = trim(toks[t])
					if (tk == "") continue
					tk_id = norm_id(tk)
					if (tk_id != "" && (tk_id in known_ids)) {
						if (gate_deps == "") gate_deps = tk_id
						else if (index("," gate_deps ",", "," tk_id ",") == 0) gate_deps = gate_deps "," tk_id
					} else {
						marker = "requires-decision"
					}
				}
			}
		}
		printf "%s\t%s\t%s\t%s\t%s\n", pid, row_desc[r], marker, cref, gate_deps
	}
}
'

#######################################
# Extract a named top-level `## ` section block from a Markdown issue body.
#
# Args: $1=body, $2=heading_kind ("phases" | "children")
# Output: section body lines on stdout
# Returns: 0 always
#######################################
_extract_named_phase_block() {
	local body="$1"
	local kind="$2"
	[[ -n "$body" ]] || return 0

	printf '%s\n' "$body" | awk -v kind="$kind" '
		BEGIN { in_sec = 0 }
		{
			low = tolower($0)
			if (kind == "phases" && low ~ /^##[[:space:]]+phases?([[:space:]]|$)/) {
				in_sec = 1; next
			}
			if (kind == "children" && low ~ /^##[[:space:]]+(children|child[[:space:]]+issues|sub-?tasks|sub-?issues)([[:space:]]|$)/) {
				in_sec = 1; next
			}
			if (in_sec && /^##[[:space:]]/) { exit }
			if (in_sec) { print }
		}
	'
	return 0
}

#######################################
# Parse a Markdown phase table inside a single section block.
# Emits 5-column TSV: <phase_id>\t<desc>\t<marker>\t<child_ref>\t<gate_deps>
#
# Args: $1=section_block
# Returns: 0 always
#######################################
_parse_phase_table_from_block() {
	local block="$1"
	[[ -n "$block" ]] || return 0

	printf '%s\n' "$block" | awk "${_PHASE_TABLE_AWK_COMMON}${_PHASE_TABLE_AWK_PARSE_HELPERS}"'
		BEGIN { state = 0; row_count = 0; header_cols = 0; id_col = 1; desc_col = 2; gate_col = 0; child_col = 0 }
		{
			if (state == 0) {
				if ($0 ~ /^[[:space:]]*\|.*\|[[:space:]]*$/) {
					nc = split_row($0, hdr); h1 = tolower(hdr[1])
					if (nc >= 2 && (h1 == "#" || h1 == "phase" || h1 == "step" || h1 == "id")) {
						header_cols = nc; desc_col = 2; gate_col = 0; child_col = 0
						for (i = 2; i <= nc; i++) {
							hi = tolower(hdr[i])
							if (hi ~ /^(scope|description|task|title|summary|what|name)$/) desc_col = i
							else if (hi ~ /^(gate|gates|depends|dependencies|blocked|blocker|trigger)$/) gate_col = i
							else if (hi ~ /^(issue|child|ref|tracker|pr\/issue)$/) child_col = i
						}
						state = 1; next
					}
				}
				scan_lead_refs($0); next
			}
			if (state == 1) {
				if (is_sep_row($0)) { state = 2; next }
				state = 0; scan_lead_refs($0); next
			}
			if (state == 2) {
				if ($0 !~ /^[[:space:]]*\|.*\|[[:space:]]*$/) { state = 3; scan_lead_refs($0); next }
				nc = split_row($0, cells); pid = norm_id(cells[id_col])
				if (pid == "") next
				desc = (desc_col <= nc) ? cells[desc_col] : ""
				gate_raw = ""
				if (gate_col > 0) {
					g_idx = (gate_col == header_cols && nc >= gate_col) ? nc : gate_col
					if (g_idx <= nc) gate_raw = cells[g_idx]
				}
				cref = (child_col > 0 && child_col <= nc) ? extract_first_ref(cells[child_col]) : ""
				if (cref == "") cref = extract_trailing_ref(desc)
				req_dec = (index(tolower($0), "[requires-decision]") > 0) ? 1 : 0
				sub(/[[:space:]]*\[#[0-9]+\]\([^)]*\)[[:space:]]*$/, "", desc)
				sub(/[[:space:]]*#[0-9]+[[:space:]]*$/, "", desc)
				sub(/[[:space:]]*\[(auto-fire|requires-decision)[^]]*\][[:space:]]*$/, "", desc)
				gsub(/\t/, " ", desc); desc = trim(desc)
				if (desc == "") next
				row_count++
				row_id[row_count] = pid; row_desc[row_count] = desc; row_child[row_count] = cref
				row_gate[row_count] = gate_raw; row_req_dec[row_count] = req_dec; known_ids[pid] = 1
				next
			}
			scan_lead_refs($0)
		}
		END { emit_table_rows() }
	'
	return 0
}

#######################################
# Parse a Markdown phase table from a parent issue body (`## Phases` then `## Children`).
#
# Args: $1=parent_body
# Returns: 0 always
#######################################
_parse_phase_table_in_body() {
	local body="$1"
	[[ -n "$body" ]] || return 0

	local block="" rows=""
	block=$(_extract_named_phase_block "$body" "phases")
	if [[ -n "$block" ]]; then
		rows=$(_parse_phase_table_from_block "$block")
		if [[ -n "$rows" ]]; then
			printf '%s\n' "$rows"
			return 0
		fi
	fi

	block=$(_extract_named_phase_block "$body" "children")
	if [[ -n "$block" ]]; then
		rows=$(_parse_phase_table_from_block "$block")
		if [[ -n "$rows" ]]; then
			printf '%s\n' "$rows"
			return 0
		fi
	fi
	return 0
}

#######################################
# Record `#<child_issue_num>` onto a matching Markdown phase table row inside
# `## Phases` or `## Children`. Idempotent when the ref already exists.
#
# Args: $1=body, $2=phase_id, $3=child_issue_num
# Returns: 0 always
#######################################
_phase_table_body_with_child_ref() {
	local body="$1"
	local phase_id="$2"
	local child_issue_num="$3"
	local target_id
	target_id=$(printf '%s' "$phase_id" | tr '[:upper:]' '[:lower:]')

	printf '%s\n' "$body" | awk -v target="$target_id" -v c="$child_issue_num" "${_PHASE_TABLE_AWK_COMMON}"'
		BEGIN { in_sec = 0; tstate = 0; filed = 0; desc_col = 2; child_col = 0 }
		/^##[[:space:]]/ {
			low = tolower($0)
			in_sec = (low ~ /^##[[:space:]]+(phases?|children|child[[:space:]]+issues|sub-?tasks|sub-?issues)([[:space:]]|$)/) ? 1 : 0
			tstate = 0; print; next
		}
		in_sec && !filed {
			if (tstate == 0 && $0 ~ /^[[:space:]]*\|.*\|[[:space:]]*$/) {
				nc = split_row($0, hdr); h1 = tolower(hdr[1])
				if (nc >= 2 && (h1 == "#" || h1 == "phase" || h1 == "step" || h1 == "id")) {
					desc_col = 2; child_col = 0
					for (i = 2; i <= nc; i++) {
						hi = tolower(hdr[i])
						if (hi ~ /^(scope|description|task|title|summary|what|name)$/) desc_col = i
						else if (hi ~ /^(issue|child|ref|tracker|pr\/issue)$/) child_col = i
					}
					tstate = 1
				}
				print; next
			}
			if (tstate == 1) { tstate = is_sep_row($0) ? 2 : 0; print; next }
			if (tstate == 2) {
				if ($0 !~ /^[[:space:]]*\|.*\|[[:space:]]*$/) { tstate = 0; print; next }
				nc = split_row($0, cells)
				if (norm_id(cells[1]) == target) {
					filed = 1; end_re = "([^0-9]|$)"
					if ($0 !~ ("#" c end_re)) {
						tcol = (child_col > 0 && child_col <= nc) ? child_col : desc_col
						if (tcol <= nc) {
							cells[tcol] = (child_col > 0 && cells[tcol] == "") ? ("#" c) : (cells[tcol] " #" c)
							out_line = "|"
							for (i = 1; i <= nc; i++) out_line = out_line " " cells[i] " |"
							print out_line; next
						}
					}
				}
			}
		}
		{ print }
	'
	return 0
}

#######################################
# Split a 4- or 5-column tab-separated phase row without bash IFS-whitespace
# collapsing empty column 4 (child_ref) into column 5 (gate_deps).
#
# Args: $1=row
# Returns: 0 always
#######################################
_split_phase_row() {
	local row="$1" rest=""
	_PHASE_ROW_NUM="${row%%$'\t'*}"
	rest="${row#*$'\t'}"
	_PHASE_ROW_DESC="${rest%%$'\t'*}"
	rest="${rest#*$'\t'}"
	_PHASE_ROW_MARKER="${rest%%$'\t'*}"
	rest="${rest#*$'\t'}"
	if [[ "$rest" == *$'\t'* ]]; then
		_PHASE_ROW_CHILD="${rest%%$'\t'*}"
		_PHASE_ROW_GATES="${rest#*$'\t'}"
	else
		_PHASE_ROW_CHILD="$rest"
		_PHASE_ROW_GATES=""
	fi
	return 0
}

#######################################
# Check whether every comma-separated phase ID in `gate_deps` has a filed
# child issue whose GitHub state is closed. Fails closed on missing refs or
# API errors.
#
# Args: $1=gate_deps_csv, $2=phases_tsv, $3=repo_slug, $4=known_closed_child (optional)
# Returns: 0 if all gate dependencies are closed (or none), 1 otherwise
#######################################
_phase_gate_deps_satisfied() {
	local gate_deps="$1"
	local phases="$2"
	local repo_slug="$3"
	local known_closed_child="${4:-}"
	[[ -n "$gate_deps" ]] || return 0

	local remaining="$gate_deps" dep_id="" dep_child="" dep_state=""
	while [[ -n "$remaining" ]]; do
		if [[ "$remaining" == *,* ]]; then
			dep_id="${remaining%%,*}"
			remaining="${remaining#*,}"
		else
			dep_id="$remaining"
			remaining=""
		fi
		[[ -n "$dep_id" ]] || continue

		dep_child=$(printf '%s\n' "$phases" | awk -F'\t' -v id="$dep_id" '$1 == id { print $4; exit }')
		[[ "$dep_child" =~ ^[0-9]+$ ]] || return 1
		if [[ -n "$known_closed_child" && "$dep_child" == "$known_closed_child" ]]; then
			continue
		fi
		dep_state=$(gh api "repos/${repo_slug}/issues/${dep_child}" \
			--jq '.state // ""' 2>/dev/null | tr '[:upper:]' '[:lower:]') || dep_state=""
		[[ "$dep_state" == "closed" ]] || return 1
	done
	return 0
}

#######################################
# Best-effort link a newly created phase child as a native GitHub sub-issue
# of its parent via the GraphQL addSubIssue mutation. Never fails the caller.
#
# Args: $1=parent_issue, $2=child_issue, $3=repo_slug
# Returns: 0 always
#######################################
_phase_link_native_sub_issue() {
	local parent_issue="$1"
	local child_issue="$2"
	local repo_slug="$3"
	[[ "$parent_issue" =~ ^[0-9]+$ && "$child_issue" =~ ^[0-9]+$ && -n "$repo_slug" ]] || return 0

	local parent_node_id="" child_node_id=""
	parent_node_id=$(gh api "repos/${repo_slug}/issues/${parent_issue}" \
		--jq '.node_id // ""' 2>/dev/null) || parent_node_id=""
	child_node_id=$(gh api "repos/${repo_slug}/issues/${child_issue}" \
		--jq '.node_id // ""' 2>/dev/null) || child_node_id=""
	[[ -n "$parent_node_id" && -n "$child_node_id" ]] || return 0

	# shellcheck disable=SC2016  # GraphQL variables are literal strings
	gh api graphql -H "GraphQL-Features: sub_issues" \
		-f query='mutation($parentId:ID!,$subIssueId:ID!){addSubIssue(input:{issueId:$parentId,subIssueId:$subIssueId}){issue{number}}}' \
		-f "parentId=${parent_node_id}" \
		-f "subIssueId=${child_node_id}" >/dev/null 2>&1 || true
	return 0
}
