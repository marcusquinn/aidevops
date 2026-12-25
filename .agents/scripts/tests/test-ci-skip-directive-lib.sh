#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
# Tests for ci-skip-directive-lib.sh (GH#42966)
set -u
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)" || exit 1
# shellcheck source=../ci-skip-directive-lib.sh
source "${SCRIPT_DIR}/ci-skip-directive-lib.sh"

fail=0
check() {
	local name="$1" want="$2" got="$3"
	if [[ "$want" == "$got" ]]; then
		printf 'PASS %s\n' "$name"
	else
		printf 'FAIL %s (want %s got %s)\n' "$name" "$want" "$got"
		fail=1
	fi
	return 0
}

d=$(mktemp -d) || exit 1
[[ -n "$d" && -d "$d" ]] || exit 1
trap 'rm -rf "$d"' EXIT
git -C "$d" init -q || exit 1
commit() {
	git -C "$d" -c user.name=t -c user.email=t@example.com -c commit.gpgsign=false commit -q --allow-empty "$@" || return 1
	return 0
}

commit -m "fix: x" -m "dropped inherited [skip ci] directives"
rc=0
ci_skip_directive_in_head_body HEAD "$d" || rc=$?
check "quoted body flagged" 0 "$rc"

commit -m "chore: sync [skip ci]"
rc=0
ci_skip_directive_in_head_body HEAD "$d" || rc=$?
check "subject bookkeeping exempt" 1 "$rc"
rc=0
ci_skip_directive_in_head HEAD "$d" || rc=$?
check "subject detected by full detector" 0 "$rc"

commit -m "fix: y" -m "skip-checks: true"
rc=0
ci_skip_directive_in_head_body HEAD "$d" || rc=$?
check "trailer flagged" 0 "$rc"

commit -m "fix: clean"
rc=0
ci_skip_directive_in_head HEAD "$d" || rc=$?
check "clean not flagged" 1 "$rc"

# GH#43691: planning-only direct commit skip directive set includes Render token
check "planning directives include [skip ci] and [skip render]" "[skip ci] [skip render]" "$CI_SKIP_PLANNING_DIRECTIVES"
check "append directives to bare subject" "chore: sync [skip ci] [skip render]" "$(ci_skip_append_planning_directives "chore: sync")"
check "append missing Render token without duplicating [skip ci]" "chore: sync [skip ci] [skip render]" "$(ci_skip_append_planning_directives "chore: sync [skip ci]")"
check "append directives idempotent" "chore: sync [skip ci] [skip render]" "$(ci_skip_append_planning_directives "chore: sync [skip ci] [skip render]")"
multiline_msg=$'chore: sync\n\nBody line'
expected_multiline=$'chore: sync [skip ci] [skip render]\n\nBody line'
check "append directives preserves commit body" "$expected_multiline" "$(ci_skip_append_planning_directives "$multiline_msg")"
rc=0
ci_skip_directive_in_text "feat: app change [skip render]" || rc=$?
check "Render token alone does not trigger GitHub CI-skip detector" 1 "$rc"

# GH#43714: per-repo and env extra skip directives + PR branch stripping
repo_cfg_dir="${d}/repo-cfg"
mkdir -p "$repo_cfg_dir"
printf '{"planning_skip_directives":["[skip netlify]","[vercel skip]"]}\n' >"${repo_cfg_dir}/.aidevops.json"
check "per-repo .aidevops.json array appends extra tokens" \
	"chore: sync [skip ci] [skip render] [skip netlify] [vercel skip]" \
	"$(ci_skip_append_planning_directives "chore: sync" "owner/repo" "$repo_cfg_dir")"
check "per-repo extra tokens do not duplicate existing token" \
	"chore: sync [skip netlify] [skip ci] [skip render] [vercel skip]" \
	"$(ci_skip_append_planning_directives "chore: sync [skip netlify]" "owner/repo" "$repo_cfg_dir")"
check "per-repo extra tokens fully idempotent" \
	"chore: sync [skip ci] [skip render] [skip netlify] [vercel skip]" \
	"$(ci_skip_append_planning_directives "chore: sync [skip ci] [skip render] [skip netlify] [vercel skip]" "owner/repo" "$repo_cfg_dir")"
check "strip removes built-in and per-repo tokens for PR commits" \
	"chore: sync" \
	"$(ci_skip_strip_planning_directives "chore: sync [skip ci] [skip render] [skip netlify] [vercel skip]" "owner/repo" "$repo_cfg_dir")"

repos_json_file="${d}/repos.json"
printf '{"initialized_repos":[{"slug":"owner/from-repos-json","planning_skip_directives":"[skip fly]"}]}\n' >"$repos_json_file"
check "repos.json string fallback appends extra token" \
	"chore: sync [skip ci] [skip render] [skip fly]" \
	"$(AIDEVOPS_REPOS_JSON="$repos_json_file" ci_skip_append_planning_directives "chore: sync" "owner/from-repos-json" "${d}/no-config")"
check "env override appends extra bracketed tokens" \
	"chore: sync [skip ci] [skip render] [skip cloudflare] [skip railway]" \
	"$(AIDEVOPS_PLANNING_EXTRA_SKIP_DIRECTIVES="[skip cloudflare] [skip railway]" ci_skip_append_planning_directives "chore: sync")"

exit "$fail"
