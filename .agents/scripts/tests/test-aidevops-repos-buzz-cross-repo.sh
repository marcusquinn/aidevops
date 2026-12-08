#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Marcus Quinn
# Regression tests for GH#42170: registry-wide buzz.cross_repo_default,
# locked CLI setter (`aidevops repos buzz-cross-repo`), `repos list` status,
# and `aidevops buzz status` routable repo summary.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)" || exit 1
REPO_ROOT="$(cd "${SCRIPT_DIR}/../../.." && pwd)" || exit 1
TEST_ROOT="$(mktemp -d "${TMPDIR:-/tmp}/aidevops-buzz-cross-repo.XXXXXX")"
trap 'rm -rf "$TEST_ROOT"' EXIT

export HOME="${TEST_ROOT}/home"
CONFIG_DIR="${HOME}/.config/aidevops"
REPOS_FILE="${CONFIG_DIR}/repos.json"
BUZZ_MAINT="${TEST_ROOT}/buzz-maint"
BUZZ_CONTRIB="${TEST_ROOT}/buzz-contrib"
BUZZ_DORMANT="${TEST_ROOT}/buzz-dormant"
BUZZ_LOCAL="${TEST_ROOT}/buzz-local"
mkdir -p "$CONFIG_DIR" "$BUZZ_MAINT" "$BUZZ_CONTRIB" "$BUZZ_DORMANT" "$BUZZ_LOCAL"

fail() {
	local msg="$1"
	printf 'FAIL %s\n' "$msg" >&2
	return 1
}

jq -n --arg m "$BUZZ_MAINT" --arg c "$BUZZ_CONTRIB" --arg d "$BUZZ_DORMANT" --arg l "$BUZZ_LOCAL" --arg g "${TEST_ROOT}/git" --arg w "${TEST_ROOT}/worktrees" '{
	initialized_repos: [
		{path: $m, slug: "org/maint", role: "maintainer", version: "1.0.0", features: ["planning"]},
		{path: $c, slug: "org/contrib", role: "contributor", version: "1.0.0", features: ["planning"]},
		{path: $d, slug: "org/dormant", role: "maintainer", maintenance: false, version: "1.0.0", features: ["planning"]},
		{path: $l, slug: "org/local", role: "maintainer", local_only: true, version: "1.0.0", features: ["planning"]}
	],
	git_parent_dirs: [$g],
	worktree_base_dir: $w
}' >"$REPOS_FILE"

cp "$REPOS_FILE" "${REPOS_FILE}.before"
help_out=$(bash "$REPO_ROOT/aidevops.sh" repos buzz-cross-repo --help)
[[ "$help_out" == *"aidevops repos buzz-cross-repo"* ]] || fail "--help omitted usage"
cmp -s "$REPOS_FILE" "${REPOS_FILE}.before" || fail "--help modified repos.json"
printf 'PASS buzz-cross-repo --help is read-only\n'

bash "$REPO_ROOT/aidevops.sh" repos buzz-cross-repo default on >/dev/null
jq -e '.buzz.cross_repo_default == true' "$REPOS_FILE" >/dev/null || fail "default on did not set buzz.cross_repo_default"
list_out=$(bash "$REPO_ROOT/aidevops.sh" repos list)
[[ "$list_out" == *"Buzz cross-repo: on (default)"* ]] || fail "repos list omitted on (default)"
printf 'PASS default on sets buzz.cross_repo_default and renders in repos list\n'

status_out=$(AIDEVOPS_BUZZ_STATUS_SKIP_DOCTOR=1 bash "$REPO_ROOT/.agents/scripts/buzz-desktop-helper.sh" status)
[[ "$status_out" == *"Buzz cross-repo routing: 1 routable repo(s) (default: on)"* ]] || fail "buzz status count wrong: $status_out"
printf 'PASS buzz status reports 1 routable repo under default on\n'

bash "$REPO_ROOT/aidevops.sh" repos buzz-cross-repo org/maint off >/dev/null
jq -e '.initialized_repos[] | select(.slug == "org/maint") | .buzz_cross_repo == false' "$REPOS_FILE" >/dev/null || fail "per-repo off failed"
list_out=$(bash "$REPO_ROOT/aidevops.sh" repos list)
[[ "$list_out" == *"Buzz cross-repo: off (override)"* ]] || fail "repos list omitted off (override)"
status_out=$(AIDEVOPS_BUZZ_STATUS_SKIP_DOCTOR=1 bash "$REPO_ROOT/.agents/scripts/buzz-desktop-helper.sh" status)
[[ "$status_out" == *"Buzz cross-repo routing: 0 routable repo(s) (default: on)"* ]] || fail "buzz status did not reflect per-repo false override: $status_out"
printf 'PASS per-repo off override beats default and updates status/list\n'

bash "$REPO_ROOT/aidevops.sh" repos buzz-cross-repo org/maint unset >/dev/null
jq -e '.initialized_repos[] | select(.slug == "org/maint") | (has("buzz_cross_repo") | not)' "$REPOS_FILE" >/dev/null || fail "per-repo unset failed"

bash "$REPO_ROOT/aidevops.sh" repos buzz-cross-repo default off >/dev/null
jq -e '.buzz.cross_repo_default == false' "$REPOS_FILE" >/dev/null || fail "default off failed"

bash "$REPO_ROOT/aidevops.sh" repos buzz-cross-repo --all on >/dev/null
jq -e '.initialized_repos[] | select(.slug == "org/maint") | .buzz_cross_repo == true' "$REPOS_FILE" >/dev/null || fail "--all on did not enable maintained repo"
jq -e '.initialized_repos[] | select(.slug == "org/contrib") | (has("buzz_cross_repo") | not)' "$REPOS_FILE" >/dev/null || fail "--all on touched contributor repo"
jq -e '.initialized_repos[] | select(.slug == "org/dormant") | (has("buzz_cross_repo") | not)' "$REPOS_FILE" >/dev/null || fail "--all on touched dormant repo"
jq -e '.initialized_repos[] | select(.slug == "org/local") | (has("buzz_cross_repo") | not)' "$REPOS_FILE" >/dev/null || fail "--all on touched local_only repo"
printf 'PASS --all on opts in only maintained repositories\n'

bash "$REPO_ROOT/aidevops.sh" repos buzz-cross-repo --all unset >/dev/null
jq -e 'all(.initialized_repos[]; has("buzz_cross_repo") | not)' "$REPOS_FILE" >/dev/null || fail "--all unset did not clear overrides"
printf 'PASS --all unset clears per-repo overrides\n'

printf 'All buzz-cross-repo CLI tests passed\n'
exit 0
