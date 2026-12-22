#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
# dependabot-alert-monitor.sh - create worker-ready issues for grouped dependency alerts

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=shared-constants.sh
source "${SCRIPT_DIR}/shared-constants.sh"
# shellcheck source=infrastructure-advisory-lib.sh
source "${SCRIPT_DIR}/infrastructure-advisory-lib.sh"

DEPENDABOT_ALERT_MONITOR_STATE_DIR="${DEPENDABOT_ALERT_MONITOR_STATE_DIR:-${HOME}/.aidevops/cache/dependabot-alert-monitor}"
DEPENDABOT_ALERT_MONITOR_REPOS_JSON="${DEPENDABOT_ALERT_MONITOR_REPOS_JSON:-${AIDEVOPS_REPOS_JSON:-${HOME}/.config/aidevops/repos.json}}"
DEPENDABOT_ALERT_MONITOR_MAX_REPOS="${DEPENDABOT_ALERT_MONITOR_MAX_REPOS:-50}"
DEPENDABOT_ALERT_MONITOR_CORE_RESERVE="${DEPENDABOT_ALERT_MONITOR_CORE_RESERVE:-250}"
DEPENDABOT_ALERT_MONITOR_CORE_COST_PER_REPO="${DEPENDABOT_ALERT_MONITOR_CORE_COST_PER_REPO:-2}"
# GH#42387: per-repo "alerts disabled/inaccessible" markers live here and are
# trusted for DISABLED_TTL_SECONDS (default 24h) before the repo is re-checked.
DEPENDABOT_ALERT_MONITOR_CACHE_DIR="${DEPENDABOT_ALERT_MONITOR_CACHE_DIR:-${DEPENDABOT_ALERT_MONITOR_STATE_DIR}}"
DEPENDABOT_ALERT_MONITOR_DISABLED_TTL_SECONDS="${DEPENDABOT_ALERT_MONITOR_DISABLED_TTL_SECONDS:-86400}"
_DAM_RATE_LIMIT_RC=75

_dam_log() {
  local message="$1"
  if [[ -n "${LOGFILE:-}" ]]; then
    printf '[dependabot-alert-monitor] %s\n' "$message" >>"$LOGFILE" 2>/dev/null || true
  else
    printf '[dependabot-alert-monitor] %s\n' "$message" >&2
  fi
  return 0
}

_dam_slug_key() {
  local repo_slug="$1"
  printf '%s\n' "$repo_slug" | tr '/:' '__'
  return 0
}

_dam_state_file_for_repo() {
  local repo_slug="$1"
  local slug_key=""
  slug_key="$(_dam_slug_key "$repo_slug")"
  printf '%s/%s.keys\n' "$DEPENDABOT_ALERT_MONITOR_STATE_DIR" "$slug_key"
  return 0
}

_dam_is_recently_seen() {
  local repo_slug="$1"
  local group_key="$2"
  local state_file=""
  state_file="$(_dam_state_file_for_repo "$repo_slug")"
  [[ -f "$state_file" ]] || return 1
  grep -Fxq -- "$group_key" "$state_file" 2>/dev/null
  return $?
}

_dam_record_seen() {
  local repo_slug="$1"
  local group_key="$2"
  local state_file=""
  state_file="$(_dam_state_file_for_repo "$repo_slug")"
  mkdir -p "$DEPENDABOT_ALERT_MONITOR_STATE_DIR" 2>/dev/null || return 0
  if ! _dam_is_recently_seen "$repo_slug" "$group_key"; then
    printf '%s\n' "$group_key" >>"$state_file" 2>/dev/null || true
  fi
  return 0
}

_dam_list_repos() {
  local repos_json="$1"
  [[ -f "$repos_json" ]] || return 1
  jq -r '
    .initialized_repos[]?
    | select(.maintenance != false)
    | select((.pulse // false) == true)
    | select((.local_only // false) == false)
    | select(.dependabot_alert_monitor != false)
    | select((.role // "maintainer") != "contributor")
    | select((.slug // "") != "")
    | [.slug, (.path // "")] | @tsv
  ' "$repos_json" 2>/dev/null
  return $?
}

_dam_core_remaining() {
  local remaining=""
  remaining=$(AIDEVOPS_GH_ROUTE_DECISION="dependabot-alert-monitor-core-budget-rest" \
    gh api rate_limit --jq '.resources.core.remaining // empty' 2>/dev/null) || return 1
  [[ "$remaining" =~ ^[0-9]+$ ]] || return 1
  printf '%s\n' "$remaining"
  return 0
}

_dam_core_budget_allows_scan() {
  local repo_count="$1"
  local reserve="$DEPENDABOT_ALERT_MONITOR_CORE_RESERVE"
  local cost_per_repo="$DEPENDABOT_ALERT_MONITOR_CORE_COST_PER_REPO"
  local remaining=""
  local required=0
  [[ "$repo_count" =~ ^[0-9]+$ ]] || return 1
  [[ "$reserve" =~ ^[0-9]+$ ]] || reserve=250
  [[ "$cost_per_repo" =~ ^[1-9][0-9]*$ ]] || cost_per_repo=2
  remaining=$(_dam_core_remaining) || {
    _dam_log "core rate-limit state unavailable; skipping optional Dependabot fanout"
    return 1
  }
  required=$((reserve + (repo_count * cost_per_repo)))
  if [[ "$remaining" -lt "$required" ]]; then
    _dam_log "core budget insufficient for Dependabot fanout: remaining=${remaining}, required=${required} (reserve=${reserve}, repos=${repo_count}, cost_per_repo=${cost_per_repo}); skipping"
    return 1
  fi
  return 0
}

_dam_error_is_rate_limit() {
  local error_text="$1"
  local normalized=""
  normalized=$(printf '%s' "$error_text" | tr '[:upper:]' '[:lower:]')
  case "$normalized" in
    *"rate limit"* | *"abuse detection"* | *"temporarily blocked"*) return 0 ;;
  esac
  return 1
}

# A non-rate-limit diagnostic that proves the repo's alert endpoint is
# configured off (not a transient or budget failure).
_dam_error_is_alerts_disabled() {
  local error_text="$1"
  local normalized=""
  normalized=$(printf '%s' "$error_text" | tr '[:upper:]' '[:lower:]')
  case "$normalized" in
    *"dependabot alerts are disabled"* | *"vulnerability alerts are disabled"*) return 0 ;;
  esac
  return 1
}

_dam_error_is_http_403() {
  local error_text="$1"
  [[ "$error_text" == *"(HTTP 403)"* || "$error_text" == *"HTTP 403"* ]]
  return $?
}

_dam_disabled_marker_for_repo() {
  local repo_slug="$1"
  local slug_key=""
  slug_key="$(_dam_slug_key "$repo_slug")"
  printf '%s/%s.disabled\n' "$DEPENDABOT_ALERT_MONITOR_CACHE_DIR" "$slug_key"
  return 0
}

_dam_record_disabled() {
  local repo_slug="$1"
  local marker=""
  marker="$(_dam_disabled_marker_for_repo "$repo_slug")"
  mkdir -p "$DEPENDABOT_ALERT_MONITOR_CACHE_DIR" 2>/dev/null || return 0
  printf '%s\n' "$(date +%s)" >"$marker" 2>/dev/null || true
  return 0
}

_dam_clear_disabled() {
  local repo_slug="$1"
  local marker=""
  marker="$(_dam_disabled_marker_for_repo "$repo_slug")"
  [[ -f "$marker" ]] || return 0
  rm -f "$marker" 2>/dev/null || true
  return 0
}

# Return 0 when a recorded disabled-alerts marker is still within its TTL.
# Malformed, future-dated, or expired markers are treated as absent.
_dam_disabled_cache_fresh() {
  local repo_slug="$1"
  local ttl="$DEPENDABOT_ALERT_MONITOR_DISABLED_TTL_SECONDS"
  local marker="" recorded="" now=0
  [[ "$ttl" =~ ^[0-9]+$ ]] || ttl=86400
  [[ "$ttl" -gt 0 ]] || return 1
  marker="$(_dam_disabled_marker_for_repo "$repo_slug")"
  [[ -f "$marker" ]] || return 1
  recorded=$(<"$marker") || return 1
  recorded="${recorded%%[[:space:]]*}"
  [[ "$recorded" =~ ^[1-9][0-9]*$ ]] || return 1
  now=$(date +%s)
  [[ "$recorded" -le "$now" && $((now - recorded)) -lt "$ttl" ]] || return 1
  return 0
}

# Return 0 only for a proven-dormant repo. Fail-open: when the pulse dormancy
# gate is not loaded (standalone runs) or the state is unknown/woken, scan.
_dam_repo_proven_dormant() {
  local repo_slug="$1"
  declare -F pulse_repo_scan_allowed >/dev/null 2>&1 || return 1
  if pulse_repo_scan_allowed "$repo_slug"; then
    return 1
  fi
  return 0
}

_dam_fetch_alert_groups() {
  local repo_slug="$1"
  local dry_run="${2:-0}"
  local alerts_json=""
  local error_file=""
  local error_text=""
  local fetch_rc=0
  error_file=$(mktemp "${AIDEVOPS_TEMP_DIR:-${TMPDIR:-/tmp}}/dependabot-alert-fetch.XXXXXX") || return 1
  alerts_json=$(AIDEVOPS_GH_ROUTE_DECISION="dependabot-alert-monitor-alerts-rest" \
    gh api --paginate --slurp "repos/${repo_slug}/dependabot/alerts?state=open&per_page=100" 2>"$error_file")
  fetch_rc=$?
  if [[ "$fetch_rc" -ne 0 ]]; then
    error_text=$(<"$error_file")
    rm -f "$error_file" 2>/dev/null || true
    if _dam_error_is_rate_limit "$error_text"; then
      return "$_DAM_RATE_LIMIT_RC"
    fi
    # The diagnostic already proves a configuration 403: cache it without
    # spending another core request on the rate_limit endpoint (GH#42387).
    if _dam_error_is_alerts_disabled "$error_text"; then
      [[ "$dry_run" == "1" ]] || _dam_record_disabled "$repo_slug"
      return 1
    fi
    local remaining=""
    remaining=$(_dam_core_remaining 2>/dev/null) || remaining=""
    [[ "$remaining" == "0" ]] && return "$_DAM_RATE_LIMIT_RC"
    # Any other 403 with proven remaining budget is a per-repo access refusal.
    if [[ "$remaining" =~ ^[1-9][0-9]*$ ]] && _dam_error_is_http_403 "$error_text"; then
      [[ "$dry_run" == "1" ]] || _dam_record_disabled "$repo_slug"
    fi
    return 1
  fi
  rm -f "$error_file" 2>/dev/null || true
  [[ "$dry_run" == "1" ]] || _dam_clear_disabled "$repo_slug"
  # One package upgrade remediates every alert for that package, so the package
  # (not package+patched version) is the unit of work and of the issue title
  # (GH#38328). Patched versions are listed, never ordered: version ordering is
  # ecosystem-specific and lexical sorting is wrong ("1.10" < "1.9").
  printf '%s\n' "$alerts_json" | jq -r '
    [ .[][]?
      | select(.state == "open")
      | {
          package: (.dependency.package.name // "unknown"),
          ecosystem: (.dependency.package.ecosystem // "unknown"),
          manifest: (.dependency.manifest_path // "unknown"),
          severity: (.security_advisory.severity // "unknown"),
          patched: (.security_vulnerability.first_patched_version.identifier // "")
        }
    ]
    | sort_by(.package, .ecosystem)
    | group_by([.package, .ecosystem])[]?
    | {
        package: .[0].package,
        ecosystem: .[0].ecosystem,
        patched: ([.[].patched | select(. != "")] | unique | join(", ")),
        manifests: ([.[].manifest] | unique | join(", ")),
        severities: ([.[].severity] | unique | join(", ")),
        count: length,
        unpatched: ([.[] | select(.patched == "")] | length)
      }
    | [.package, .ecosystem, (if .patched == "" then "none" else .patched end), .manifests, .severities, (.count|tostring), (.unpatched|tostring)] | @tsv
  ' 2>/dev/null
  return $?
}

_dam_issue_title() {
  local package_name="$1"
  local ecosystem="$2"
  local patched_version="$3"
  if [[ "$patched_version" == "none" || -z "$patched_version" ]]; then
    printf 'Investigate dependency alert: %s (%s)\n' "$package_name" "$ecosystem"
  else
    printf 'Remediate dependency alert: %s (%s)\n' "$package_name" "$ecosystem"
  fi
  return 0
}

_dam_issue_exists() {
  local repo_slug="$1"
  local title="$2"
  local issue_number=""
  issue_number=$(gh issue list --repo "$repo_slug" --state open --search "\"${title}\" in:title type:issue" --json number --limit 1 -q '.[0].number // ""' 2>/dev/null || true)
  [[ "$issue_number" =~ ^[1-9][0-9]*$ ]]
  return $?
}

_dam_ensure_labels() {
  local repo_slug="$1"
  shift
  local label=""
  for label in "$@"; do
    [[ -n "$label" ]] || continue
    gh label create "$label" --repo "$repo_slug" --color "EDEDED" --force >/dev/null 2>&1 || true
  done
  return 0
}

_dam_write_issue_body() {
  local body_file="$1"
  local package_name="$2"
  local ecosystem="$3"
  local patched_version="$4"
  local manifests="$5"
  local severities="$6"
  local alert_count="$7"
  local unpatched_count="${8:-0}"

  {
    printf '## Summary\n\n'
    printf 'GitHub dependency alerts report %s open alert(s) for %s%s%s in the %s%s%s ecosystem.\n\n' "$alert_count" '`' "$package_name" '`' '`' "$ecosystem" '`'
    printf '## Scope\n\n'
    printf '%s\n' "- Package: \`${package_name}\`"
    printf '%s\n' "- Ecosystem: \`${ecosystem}\`"
    printf '%s\n' "- Manifest path(s): \`${manifests}\`"
    printf '%s\n' "- Severity bucket(s): \`${severities}\`"
    if [[ "$patched_version" == "none" || -z "$patched_version" ]]; then
      printf '%s\n\n' '- Patched version: none reported by GitHub yet'
      printf '## How\n\n'
      printf 'Investigate whether the dependency can be removed, replaced, usage-constrained, or risk-accepted with a short code comment. Do not repeatedly file duplicate issues while GitHub reports no patched version.\n\n'
    else
      if [[ "$patched_version" == *", "* ]]; then
        printf '%s\n' "- Patched versions reported by GitHub across these alerts: \`${patched_version}\`"
      else
        printf '%s\n' "- Minimum patched version reported by GitHub: \`${patched_version}\`"
      fi
      if [[ "$unpatched_count" =~ ^[1-9][0-9]*$ ]]; then
        printf '%s\n' "- Alerts with no patched version reported yet: ${unpatched_count}"
      fi
      printf '\n## How\n\n'
      printf 'Update all affected manifest/lock files in one change so the package resolves to a version that satisfies every patched version listed above, then run the relevant package-manager audit plus the repo quality gate.\n\n'
    fi
    printf '## Verification\n\n'
    printf '%s\n' '- Run the package-manager resolver/audit for the ecosystem.'
    printf '%s\n' '- Run the repo quality gate or the closest available focused tests.'
    printf '%s\n\n' '- Confirm GitHub dependency alerts close or reduce to no-patch follow-up alerts.'
    printf '## Privacy\n\n'
    printf 'This issue intentionally uses neutral dependency-remediation wording and omits advisory IDs, CVE details, exploit descriptions, and alert URLs.\n'
  } >"$body_file"
  return 0
}

_dam_create_issue_for_group() {
  local repo_slug="$1"
  local package_name="$2"
  local ecosystem="$3"
  local patched_version="$4"
  local manifests="$5"
  local severities="$6"
  local alert_count="$7"
  local dry_run="${8:-0}"
  local unpatched_count="${9:-0}"
  local title=""
  local body_file=""
  local -a labels=()

  title="$(_dam_issue_title "$package_name" "$ecosystem" "$patched_version")"
  if _dam_issue_exists "$repo_slug" "$title"; then
    _dam_log "existing issue for ${repo_slug}: ${title}"
    return 0
  fi

  # Do not attach a needs-* hold label (such as needs-investigation) to
  # auto-dispatched no-patch alerts: Pulse excludes every needs-* label except
  # needs-secret:* via aidevops_has_non_dispatchable_label, hiding these
  # worker-actionable issues from candidate enumeration and idle wake-up.
  # The issue title ("Investigate dependency alert: ...") and body already
  # distinguish unpatched alerts from patched remediations (GH#43516).
  labels=("auto-dispatch" "origin:worker" "status:available" "tier:standard" "type:bug" "security")

  if [[ "$dry_run" == "1" ]]; then
    printf 'DRY_RUN repo=%s title=%s labels=%s\n' "$repo_slug" "$title" "${labels[*]}"
    return 0
  fi

  _dam_ensure_labels "$repo_slug" "${labels[@]}"
  body_file=$(mktemp "${TMPDIR:-/tmp}/dependabot-alert-issue.XXXXXX") || return 1
  _dam_write_issue_body "$body_file" "$package_name" "$ecosystem" "$patched_version" "$manifests" "$severities" "$alert_count" "$unpatched_count"

  local -a create_args=(--repo "$repo_slug" --title "$title" --body-file "$body_file")
  local label=""
  for label in "${labels[@]}"; do
    create_args+=(--label "$label")
  done

  local issue_url=""
  issue_url=$(gh_create_issue "${create_args[@]}" 2>&1) || {
    rm -f "$body_file" 2>/dev/null || true
    _dam_log "failed to create issue in ${repo_slug}: ${title}: ${issue_url}"
    return 1
  }
  rm -f "$body_file" 2>/dev/null || true
  _dam_log "created issue for ${repo_slug}: ${title}"
  return 0
}

# GH#43521: issue creation and label events are not atomic (#43516 took
# three seconds). Require a single creation-time application, never a re-add.
_dam_legacy_candidates() {
  local predicate=""
  predicate=$(pulse_non_dispatchable_labels_jq_definition) || return 1
  # shellcheck disable=SC2016 # Literal jq bindings follow the shared predicate.
  jq -r "$predicate"'
    if type != "array" or length == 0 or any(.[]; .errors or
        (.data.repository.issues.nodes | type != "array")) or
        .[-1].data.repository.issues.pageInfo.hasNextPage != false
    then error("incomplete legacy issue query") else . end |
    .[].data.repository.issues.nodes[] |
    select(.state == "OPEN" and .assignees.totalCount == 0 and
      (.title | test("^Investigate dependency alert: .+ \\([^)]+\\)$")) and
      .createdAt < "2026-12-22T05:23:48Z" and
      .labels.pageInfo.hasNextPage == false and .timelineItems.pageInfo.hasNextPage == false) |
    (.labels.nodes | map(.name | ascii_downcase)) as $labels |
    "needs-investigation" as $legacy |
    "status:available" as $available |
    select((["auto-dispatch","origin:worker",$available,$legacy] - $labels) == []
      and ($labels - [$legacy] | aidevops_has_non_dispatchable_label | not)
      and ($labels - [$available] | any(startswith("status:")) | not)) |
    .author.login as $author |
    (.createdAt | fromdateiso8601) as $created |
    .timelineItems.nodes as $events |
    select(($author | type == "string" and length > 0) and
      all($events[]; .label.name != null)) |
    ($events | map(select((.label.name | ascii_downcase) == $legacy))) as $hold |
    select(($hold | length) == 1 and $hold[0].__typename == "LabeledEvent" and
      $hold[0].actor.login == $author and
      ($hold[0].createdAt | fromdateiso8601 - $created | . >= 0 and . <= 5)) |
    .number' || return 1
  return 0
}

# Query the legacy population once per repo, independently of package keys
# (including already-seen or since-patched alerts). Batch history with issues
# and reject truncated histories rather than spending a REST read per issue.
_dam_migrate_legacy_holds() {
  local repo_slug="$1" dry_run="$2"
  local key="migration:legacy-investigation-v1" pages="" numbers="" number=""
  _dam_is_recently_seen "$repo_slug" "$key" && return 0
  # shellcheck disable=SC2016 # GraphQL variables are bound by gh, not Bash.
  pages=$(AIDEVOPS_GH_ROUTE_DECISION="dependabot-alert-monitor-legacy-graphql" \
    gh api graphql --paginate --slurp -f owner="${repo_slug%/*}" -f name="${repo_slug#*/}" -f query='
      query($owner:String!, $name:String!, $endCursor:String) {
        repository(owner:$owner, name:$name) {
          issues(states:[OPEN], labels:["needs-investigation"], first:25, after:$endCursor) {
            pageInfo { hasNextPage endCursor }
            nodes {
              number title state createdAt author { login } assignees(first:1) { totalCount }
              labels(first:100) { pageInfo { hasNextPage } nodes { name } }
              timelineItems(first:100, itemTypes:[LABELED_EVENT,UNLABELED_EVENT]) {
                pageInfo { hasNextPage }
                nodes {
                  __typename
                  ... on LabeledEvent { actor { login } createdAt label { name } }
                  ... on UnlabeledEvent { label { name } }
                }
              }
            }
          }
        }
      }') || return 1
  numbers=$(_dam_legacy_candidates <<<"$pages") || return 1
  while IFS= read -r number; do
    [[ -n "$number" ]] || continue
    [[ "$number" =~ ^[1-9][0-9]*$ ]] || return 1
    if [[ "$dry_run" == "1" ]]; then
      printf 'DRY_RUN repo=%s issue=%s remove-label=needs-investigation\n' "$repo_slug" "$number"
    else
      gh_issue_edit_safe "$number" --repo "$repo_slug" --remove-label needs-investigation || return 1
    fi
  done <<<"$numbers"
  [[ "$dry_run" == "1" ]] || _dam_record_seen "$repo_slug" "$key"
  return 0
}

dependabot_alert_monitor_scan_repo() {
  local repo_slug="$1"
  local dry_run="${2:-0}"
  local groups=""
  local created=0
  local skipped=0
  local package_name ecosystem patched_version manifests severities alert_count unpatched_count group_key

  if _dam_disabled_cache_fresh "$repo_slug"; then
    _dam_log "Dependabot alerts disabled/inaccessible for ${repo_slug} (cached); skipping"
    return 0
  fi

  groups="$(_dam_fetch_alert_groups "$repo_slug" "$dry_run")"
  local fetch_rc=$?
  if [[ "$fetch_rc" -eq "$_DAM_RATE_LIMIT_RC" ]]; then
    _dam_log "GitHub rate limit reached while reading Dependabot alerts for ${repo_slug}"
    return "$_DAM_RATE_LIMIT_RC"
  fi
  if [[ "$fetch_rc" -ne 0 ]]; then
    _dam_log "unable to read Dependabot alerts for ${repo_slug}; skipping"
    return 0
  fi

  _dam_migrate_legacy_holds "$repo_slug" "$dry_run" ||
    _dam_log "legacy investigation migration incomplete for ${repo_slug}; retrying next scan"

  while IFS=$'\t' read -r package_name ecosystem patched_version manifests severities alert_count unpatched_count; do
    [[ -n "$package_name" ]] || continue
    # The issue title identifies the package, so the seen-state key must too;
    # a version-scoped key let one package file one issue per patched version.
    group_key="${package_name}|${ecosystem}"
    if _dam_is_recently_seen "$repo_slug" "$group_key"; then
      if [[ "$patched_version" == "none" || -z "$patched_version" ]] || _dam_issue_exists "$repo_slug" "$(_dam_issue_title "$package_name" "$ecosystem" "$patched_version")"; then
        skipped=$((skipped + 1))
        continue
      fi
    fi
    if _dam_create_issue_for_group "$repo_slug" "$package_name" "$ecosystem" "$patched_version" "$manifests" "$severities" "$alert_count" "$dry_run" "$unpatched_count"; then
      if [[ "$dry_run" != "1" ]]; then
        _dam_record_seen "$repo_slug" "$group_key"
      fi
      created=$((created + 1))
    fi
  done <<<"$groups"

  _dam_log "repo ${repo_slug}: created_or_confirmed=${created}, skipped=${skipped}"
  return 0
}

dependabot_alert_monitor_scan_repos() {
  local repos_json="${1:-$DEPENDABOT_ALERT_MONITOR_REPOS_JSON}"
  local dry_run="${2:-0}"
  local repo_count=0
  local candidate_count=0
  local max_repos="$DEPENDABOT_ALERT_MONITOR_MAX_REPOS"
  local repo_rows=""
  local scan_rc=0
  local repo_slug repo_path

  if [[ ! -f "$repos_json" ]]; then
    _dam_log "repos.json not found at ${repos_json}; skipping"
    return 0
  fi

  [[ "$max_repos" =~ ^[1-9][0-9]*$ ]] || max_repos=50
  repo_rows=$(_dam_list_repos "$repos_json") || {
    _dam_log "unable to read managed repositories from ${repos_json}; skipping"
    return 0
  }
  while IFS=$'\t' read -r repo_slug repo_path; do
    [[ -n "$repo_slug" ]] || continue
    candidate_count=$((candidate_count + 1))
    [[ "$candidate_count" -ge "$max_repos" ]] && break
  done <<<"$repo_rows"
  [[ "$candidate_count" -gt 0 ]] || {
    _dam_log "scan complete across 0 managed repo(s)"
    return 0
  }
  _dam_core_budget_allows_scan "$candidate_count" || return 0

  while IFS=$'\t' read -r repo_slug repo_path; do
    [[ -n "$repo_slug" ]] || continue
    repo_count=$((repo_count + 1))
    if [[ "$repo_count" -gt "$max_repos" ]]; then
      _dam_log "max repo limit reached (${max_repos}); skipping remainder"
      break
    fi
    # Proven-dormant repos skip the alert read (GH#42387, pattern GH#42327).
    # A cached disabled marker skips locally first, without a dormancy probe.
    if ! _dam_disabled_cache_fresh "$repo_slug" && _dam_repo_proven_dormant "$repo_slug"; then
      _dam_log "repo ${repo_slug} proven dormant; skipping Dependabot alert read"
      continue
    fi
    dependabot_alert_monitor_scan_repo "$repo_slug" "$dry_run"
    scan_rc=$?
    if [[ "$scan_rc" -eq "$_DAM_RATE_LIMIT_RC" ]]; then
      _dam_log "stopping Dependabot fanout after rate-limit response from ${repo_slug}"
      break
    fi
  done <<<"$repo_rows"

  _dam_log "scan complete across ${repo_count} managed repo(s)"
  return 0
}

main() {
  local command="${1:-scan}"
  local repos_json="$DEPENDABOT_ALERT_MONITOR_REPOS_JSON"
  local dry_run=0
  shift || true
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --repos-json)
        repos_json="${2:-}"
        shift 2
        ;;
      --dry-run)
        dry_run=1
        shift
        ;;
      *)
        shift
        ;;
    esac
  done

  case "$command" in
    scan)
      dependabot_alert_monitor_scan_repos "$repos_json" "$dry_run"
      ;;
    *)
      printf 'Usage: dependabot-alert-monitor.sh scan [--repos-json PATH] [--dry-run]\n' >&2
      return 2
      ;;
  esac
  return $?
}

if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
  main "$@"
fi
