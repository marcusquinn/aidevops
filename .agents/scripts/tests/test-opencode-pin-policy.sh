#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn

set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)"
# shellcheck source=../shared-constants.sh
source "$REPO_ROOT/.agents/scripts/shared-constants.sh"

fail=0
assert_eq() {
	local description="$1" expected="$2" actual="$3"
	if [[ "$expected" == "$actual" ]]; then
		printf 'PASS: %s\n' "$description"
	else
		printf 'FAIL: %s (expected %s, got %s)\n' "$description" "$expected" "$actual" >&2
		fail=$((fail + 1))
	fi
	return 0
}

assert_eq "pin version is explicit" "1.19.6" "$OPENCODE_PINNED_VERSION"
assert_eq "pin platform is scoped" "Linux" "$OPENCODE_PIN_PLATFORM"
assert_eq "pin runtime is scoped" "headless" "$OPENCODE_PIN_RUNTIME_MODE"
assert_eq "introduction date is recorded" "2026-07-30" "$OPENCODE_PIN_INTRODUCED_DATE"
assert_eq "last canary is recorded" "2026-11-17" "$OPENCODE_PIN_LAST_CANARY_DATE"
assert_eq "last canary result is recorded" "pass:1.19.6" "$OPENCODE_PIN_LAST_CANARY_RESULT"
assert_eq "review deadline is recorded" "2026-11-24" "$OPENCODE_PIN_REVIEW_DEADLINE"
assert_eq "plugin compatibility signal is explicit" "1.19.6" "$OPENCODE_PLUGIN_TESTED_VERSION"

fixture_root=$(mktemp -d "${TMPDIR:-/tmp}/opencode-pin-policy.XXXXXX")
trap 'rm -rf "$fixture_root"' EXIT INT TERM
awk '/^resolve_installed_opencode_binary\(\)/, /^}/ { print }' \
	"$REPO_ROOT/.agents/scripts/opencode-pin-canary.sh" >"$fixture_root/resolver.sh"
# shellcheck source=/dev/null
source "$fixture_root/resolver.sh"
OPENCODE_CANARY_BINARY="opencode"
AIDEVOPS_TEST_UNAME_M="x86_64"
mkdir -p "$fixture_root/install/node_modules/.bin" \
	"$fixture_root/install/node_modules/opencode-linux-x64/bin"
printf '#!/usr/bin/env bash\nprintf "Error: opencode-ai postinstall was not run\\n"\n' \
	>"$fixture_root/install/node_modules/.bin/opencode"
printf '#!/usr/bin/env bash\nprintf "1.18.29\\n"\n' \
	>"$fixture_root/install/node_modules/opencode-linux-x64/bin/opencode"
chmod +x "$fixture_root/install/node_modules/.bin/opencode" \
	"$fixture_root/install/node_modules/opencode-linux-x64/bin/opencode"
resolved_binary=$(resolve_installed_opencode_binary "$fixture_root/install" "1.18.29" || true)
assert_eq "canary bypasses failing npm placeholder" \
	"$fixture_root/install/node_modules/opencode-linux-x64/bin/opencode" "$resolved_binary"
printf '#!/usr/bin/env bash\nprintf "1.18.28\\n"\n' \
	>"$fixture_root/install/node_modules/opencode-linux-x64/bin/opencode"
resolved_binary=$(resolve_installed_opencode_binary "$fixture_root/install" "1.18.29" || true)
assert_eq "canary rejects placeholder and wrong-version native binary" "" "$resolved_binary"
mkdir -p "$fixture_root/tools"
# shellcheck disable=SC2016 # The generated stub must inspect its own positional parameters.
printf '#!/usr/bin/env bash\nif [[ "${*: -1}" == "/proc/cpuinfo" ]]; then exit 1; fi\nexec /usr/bin/grep "$@"\n' \
	>"$fixture_root/tools/grep"
printf '#!/usr/bin/env bash\nprintf "musl libc\\n"\n' >"$fixture_root/tools/ldd"
chmod +x "$fixture_root/tools/grep" "$fixture_root/tools/ldd"
printf '#!/usr/bin/env bash\nprintf "1.18.29\\n"\n' \
	>"$fixture_root/install/node_modules/opencode-linux-x64/bin/opencode"
mkdir -p "$fixture_root/install/node_modules/opencode-linux-x64-musl/bin" \
	"$fixture_root/install/node_modules/opencode-linux-x64-baseline-musl/bin"
cp "$fixture_root/install/node_modules/opencode-linux-x64/bin/opencode" \
	"$fixture_root/install/node_modules/opencode-linux-x64-musl/bin/opencode"
cp "$fixture_root/install/node_modules/opencode-linux-x64/bin/opencode" \
	"$fixture_root/install/node_modules/opencode-linux-x64-baseline-musl/bin/opencode"
chmod +x "$fixture_root/install/node_modules/opencode-linux-x64-musl/bin/opencode" \
	"$fixture_root/install/node_modules/opencode-linux-x64-baseline-musl/bin/opencode"
resolved_binary=$(PATH="$fixture_root/tools:$PATH" \
	resolve_installed_opencode_binary "$fixture_root/install" "1.18.29" || true)
assert_eq "canary prefers non-AVX2 musl baseline" \
	"$fixture_root/install/node_modules/opencode-linux-x64-baseline-musl/bin/opencode" "$resolved_binary"

scope_rc=0
aidevops_opencode_pin_applies Linux headless || scope_rc=$?
assert_eq "Linux headless remains fail-closed" "0" "$scope_rc"
scope_rc=0
aidevops_opencode_pin_applies Darwin headless || scope_rc=$?
assert_eq "macOS headless is outside observed scope" "1" "$scope_rc"
scope_rc=0
aidevops_opencode_pin_applies Linux interactive || scope_rc=$?
assert_eq "interactive setup is outside observed scope" "1" "$scope_rc"

status=$(
	AIDEVOPS_AGENTS_DIR="$REPO_ROOT/.agents" PATH="/usr/bin:/bin" \
		"$REPO_ROOT/.agents/scripts/opencode-pin-canary.sh" status
)
# Check the published profile directly so a qualified promotion needs no test edit.
IFS=$'\t' read -r pin tested canary result deadline < <(
	jq -er '.profiles.v2 | [.headlessPin, .testedVersion, .lastCanaryDate, .lastCanaryResult, .reviewDeadline] | @tsv' \
		"$REPO_ROOT/.agents/configs/opencode-runtime-profiles.json"
)
[[ "$pin" == latest && "$tested" =~ ^2\.[0-9]+\.[0-9]+$ && "$result" == "pass:$tested" &&
	"$status" == *"profile=v2"* && "$status" == *"pinned=$pin"* && "$status" == *"registry-latest="* &&
	"$status" == *"plugin-tested=$tested"* &&
	"$status" == *"last-canary=$canary ($result) review-deadline=$deadline"* ]] || {
	printf 'FAIL: default (v2) status omits compatibility evidence: %s\n' "$status" >&2
	fail=$((fail + 1))
}

status_v1=$(
	AIDEVOPS_OPENCODE_PROFILE=v1 AIDEVOPS_AGENTS_DIR="$REPO_ROOT/.agents" PATH="/usr/bin:/bin" \
		"$REPO_ROOT/.agents/scripts/opencode-pin-canary.sh" status
)
[[ "$status_v1" == *"profile=v1"* && "$status_v1" == *"pinned=1.19.6"* && "$status_v1" == *"registry-latest="* &&
	"$status_v1" == *"plugin-tested=1.19.6"* &&
	"$status_v1" == *"last-canary=2026-11-17 (pass:1.19.6) review-deadline=2026-11-24"* ]] || {
	printf 'FAIL: rollback (v1) status omits compatibility evidence: %s\n' "$status_v1" >&2
	fail=$((fail + 1))
}

workflow="$REPO_ROOT/.github/workflows/opencode-pin-canary.yml"
canary_script="$REPO_ROOT/.agents/scripts/opencode-pin-canary.sh"
if grep -q 'persist-credentials: false' "$workflow" && grep -q 'record-review:' "$workflow" &&
	grep -q 'needs: linux-headless-canary' "$workflow" &&
	# GH#35753: assert a full commit-SHA pin, not one exact SHA, so reviewed
	# Dependabot action bumps do not break this credential-separation check.
	grep -Eq 'actions/download-artifact@[0-9a-f]{40}([[:space:]]|$)' "$workflow"; then
	printf 'PASS: candidate execution is separated from the issue-write token\n'
else
	printf 'FAIL: candidate execution can retain or reach repository write credentials\n' >&2
	fail=$((fail + 1))
fi
if grep -q 'env -i' "$canary_script" && grep -q 'GIT_CONFIG_GLOBAL=/dev/null' "$canary_script" &&
	grep -q 'npm_config_userconfig=/dev/null' "$canary_script" &&
	grep -q 'npm ci --omit=peer --ignore-scripts --no-audit --no-fund' "$canary_script" &&
	grep -q 'install_args+=(--ignore-scripts)' "$canary_script"; then
	printf 'PASS: package installation and candidate execution use isolated environments\n'
else
	printf 'FAIL: candidate execution is not explicitly isolated from user credentials/config\n' >&2
	fail=$((fail + 1))
fi
if grep -q 'run_isolated_probe "baseline-' "$canary_script" &&
	grep -q 'run_isolated_probe "candidate-' "$canary_script" &&
	grep -q 'canary-local-only' "$canary_script" && grep -q 'small_model:' "$canary_script" &&
	grep -q 'AIDEVOPS_MODEL_ROUTING_TABLE=' "$canary_script" && grep -q "'^RESULT=pass\$'" "$workflow"; then
	printf 'PASS: promotion requires a credential-free same-revision baseline and candidate pass\n'
else
	printf 'FAIL: promotion lacks a credential-free same-revision comparison gate\n' >&2
	fail=$((fail + 1))
fi
# shellcheck disable=SC2016 # Match literal GitHub expressions and workflow shell variables.
if grep -q 'cron:' "$workflow" && grep -q 'profile: \[v1, v2\]' "$workflow" &&
	grep -q 'AIDEVOPS_OPENCODE_PROFILE: \${{ matrix.profile }}' "$workflow" &&
	grep -q 'opencode-pin-canary-evidence-\${{ matrix.profile }}' "$workflow" &&
	grep -q 'title="Promote passing OpenCode ${PROFILE} compatibility candidate"' "$workflow"; then
	printf 'PASS: scheduled passing candidates create a promotion review\n'
else
	printf 'FAIL: scheduled passing-candidate promotion path is missing\n' >&2
	fail=$((fail + 1))
fi
if grep -q "'labels\[\]=origin:worker'" "$workflow" &&
	grep -q "'labels\[\]=auto-dispatch'" "$workflow" &&
	grep -q "'labels\[\]=tier:standard'" "$workflow" &&
	grep -q "'labels\[\]=status:available'" "$workflow" &&
	! grep -q "'labels\[\]=status:in-review'" "$workflow"; then
	printf 'PASS: generated compatibility work is available to Pulse workers\n'
else
	printf 'FAIL: generated compatibility work is not worker-dispatchable\n' >&2
	fail=$((fail + 1))
fi
# shellcheck disable=SC2016 # Match the workflow shell variable literally.
if grep -q 'title="OpenCode ${PROFILE} compatibility pin review is due"' "$workflow" &&
	grep -q 'Retain the current fail-closed pin after failed or inconclusive results' "$workflow"; then
	printf 'PASS: failed or inconclusive canaries retain the pin and create review work\n'
else
	printf 'FAIL: failed-canary retention path is missing\n' >&2
	fail=$((fail + 1))
fi
if grep -q 'AIDEVOPS_PLUGIN_HEALTH_PROBE_FILE=' "$canary_script" &&
	grep -q 'factory_initialized' "$canary_script" &&
	grep -q 'aidevops_pre_edit_check aidevops_memory' "$canary_script" &&
	grep -q "tool.get('function', {}).get('name')" "$canary_script" &&
	grep -q 'Native tool diff (baseline -> candidate' "$canary_script"; then
	printf 'PASS: probe requires plugin initialization and aidevops tools and reports native diff\n'
else
	printf 'FAIL: plugin/tool probe or native diff missing\n' >&2
	fail=$((fail + 1))
fi

# shellcheck disable=SC2016 # Match the workflow shell variable literally.
if grep -q "elif grep -q '\^RESULT=skip\$' canary-result.txt" "$workflow" &&
	grep -q 'exit 0' < <(grep -A 4 "elif grep -q '\^RESULT=skip\$' canary-result.txt" "$workflow") &&
	grep -q 'title="OpenCode ${PROFILE} compatibility pin review is due"' "$workflow"; then
	printf 'PASS: unchanged pin skips review without suppressing failed or inconclusive candidates\n'
else
	printf 'FAIL: unchanged pin incorrectly creates a compatibility review\n' >&2
	fail=$((fail + 1))
fi

exit "$fail"
