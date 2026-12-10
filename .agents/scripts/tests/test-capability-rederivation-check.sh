#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Marcus Quinn
# Tests for GH#41327 (t19515): host-fact resolvers in platform-detect.sh and
# capability-rederivation-check.sh validator.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/../../.." && pwd)"
PLATFORM_DETECT="${REPO_ROOT}/.agents/scripts/platform-detect.sh"
VALIDATOR="${REPO_ROOT}/.agents/scripts/capability-rederivation-check.sh"
ATTRIBUTION_HELPER="${REPO_ROOT}/.agents/scripts/attribution-detection-helper.sh"

PASS_COUNT=0
FAIL_COUNT=0

TMP_ROOT="$(mktemp -d)"
cleanup() {
	rm -rf "$TMP_ROOT"
	return 0
}
trap cleanup EXIT

pass() {
	local msg="$1"
	PASS_COUNT=$((PASS_COUNT + 1))
	printf '  PASS: %s\n' "$msg"
	return 0
}

fail() {
	local msg="$1"
	FAIL_COUNT=$((FAIL_COUNT + 1))
	printf '  FAIL: %s\n' "$msg" >&2
	return 0
}

assert_eq() {
	local actual="$1" expected="$2" msg="$3"
	if [[ "$actual" == "$expected" ]]; then
		pass "$msg"
	else
		fail "${msg} (expected='${expected}', actual='${actual}')"
	fi
	return 0
}

assert_contains() {
	local haystack="$1" needle="$2" msg="$3"
	if [[ "$haystack" == *"$needle"* ]]; then
		pass "$msg"
	else
		fail "${msg} (missing '${needle}' in '${haystack}')"
	fi
	return 0
}

printf '=== GH#41327 Host-Fact Resolvers & Re-derivation Validator Tests ===\n'

# 1. aidevops_host_fact_list
facts_out=$(
	# shellcheck source=../platform-detect.sh
	AIDEVOPS_PLATFORM_LIBRARY_ONLY=1 source "$PLATFORM_DETECT"
	aidevops_host_fact_list
)
assert_contains "$facts_out" "platform" "host_fact_list includes platform"
assert_contains "$facts_out" "scheduler_backend" "host_fact_list includes scheduler_backend"
assert_contains "$facts_out" "systemd_host" "host_fact_list includes systemd_host"
assert_contains "$facts_out" "binary:node" "host_fact_list includes binary:node"
assert_contains "$facts_out" "binary:shellcheck" "host_fact_list includes binary:shellcheck"

# 2. aidevops_host_fact_resolve_shellcheck: resolves via SHELLCHECK_REAL_PATH and refuses when missing
fake_bin="${TMP_ROOT}/bin"
mkdir -p "$fake_bin"
fake_sc="${fake_bin}/shellcheck.real"
printf '\177ELFfake-binary' >"$fake_sc"
chmod +x "$fake_sc"

resolved_sc=$(
	# shellcheck source=../platform-detect.sh
	AIDEVOPS_PLATFORM_LIBRARY_ONLY=1 source "$PLATFORM_DETECT"
	SHELLCHECK_REAL_PATH="$fake_sc" aidevops_host_fact_resolve_shellcheck
)
assert_contains "$resolved_sc" "shellcheck.real" "resolve_shellcheck honours SHELLCHECK_REAL_PATH"

sc_rc=0
sc_err=$(
	# shellcheck source=../platform-detect.sh
	AIDEVOPS_PLATFORM_LIBRARY_ONLY=1 source "$PLATFORM_DETECT"
	PATH="${TMP_ROOT}/empty" SHELLCHECK_REAL_PATH="" AIDEVOPS_HOST_FACT_NO_FALLBACK_PATHS=1 \
		aidevops_host_fact_resolve_shellcheck 2>&1
) || sc_rc=$?
assert_eq "$sc_rc" "1" "resolve_shellcheck returns 1 when unresolved"
assert_contains "$sc_err" "host-fact binary:shellcheck unresolved" "resolve_shellcheck prints named refusal on stderr"

# 3. aidevops_host_fact_resolve_node: resolves PATH node and refuses when missing
fake_node="${fake_bin}/node"
printf '#!/usr/bin/env bash\necho v22.0.0\n' >"$fake_node"
chmod +x "$fake_node"

resolved_node=$(
	# shellcheck source=../platform-detect.sh
	AIDEVOPS_PLATFORM_LIBRARY_ONLY=1 source "$PLATFORM_DETECT"
	PATH="${fake_bin}:/usr/bin:/bin" aidevops_host_fact_resolve_node
)
assert_contains "$resolved_node" "/node" "resolve_node resolves node from PATH"

node_rc=0
node_err=$(
	# shellcheck source=../platform-detect.sh
	AIDEVOPS_PLATFORM_LIBRARY_ONLY=1 source "$PLATFORM_DETECT"
	PATH="${TMP_ROOT}/empty" AIDEVOPS_HOST_FACT_NO_FALLBACK_PATHS=1 \
		aidevops_host_fact_resolve_node 2>&1
) || node_rc=$?
assert_eq "$node_rc" "1" "resolve_node returns 1 when unresolved"
assert_contains "$node_err" "host-fact binary:node unresolved" "resolve_node prints named refusal on stderr"

# 4. aidevops_host_fact_is_nix_managed: non-nix binary returns 1
nix_rc=0
(
	# shellcheck source=../platform-detect.sh
	AIDEVOPS_PLATFORM_LIBRARY_ONLY=1 source "$PLATFORM_DETECT"
	PATH="${fake_bin}:/usr/bin:/bin" aidevops_host_fact_is_nix_managed node
) || nix_rc=$?
assert_eq "$nix_rc" "1" "is_nix_managed returns 1 for non-/nix/store binary"

# 5. attribution-detection-helper.sh delegates scheduler selection to platform-detect.sh
attr_backend=$(
	bash -c '
		source "$1"
		AIDEVOPS_PLATFORM=linux
		AIDEVOPS_SCHEDULER=cron
		_attribution_scheduler_backend
	' _ "$ATTRIBUTION_HELPER" 2>/dev/null || true
)
if [[ "$attr_backend" == "cron" ]]; then
	pass "attribution-detection-helper _attribution_scheduler_backend honours AIDEVOPS_SCHEDULER=cron"
else
	# attribution-detection-helper executes main when run directly; check function definition if guarded
	if grep -q 'aidevops_scheduler_backend' "$ATTRIBUTION_HELPER" && ! grep -q 'uname -s' "$ATTRIBUTION_HELPER"; then
		pass "attribution-detection-helper routes scheduler backend through platform-detect.sh (no uname -s)"
	else
		fail "attribution-detection-helper did not delegate scheduler backend cleanly (got '${attr_backend}')"
	fi
fi

# 6. Validator passes on allowlisted platform-detect.sh and migrated scripts
allow_rc=0
allow_out=$(bash "$VALIDATOR" --scan-files \
	"${REPO_ROOT}/.agents/scripts/platform-detect.sh" \
	"${REPO_ROOT}/.agents/scripts/attribution-detection-helper.sh" \
	"${REPO_ROOT}/.agents/scripts/auto-update-helper.sh" \
	"${REPO_ROOT}/.agents/scripts/aidevops-update-check.sh" \
	"${REPO_ROOT}/.agents/scripts/pulse-cleanup-worktree-removal.sh" \
	"${REPO_ROOT}/.agents/scripts/repo-aidevops-health-status.sh" 2>&1) || allow_rc=$?
assert_eq "$allow_rc" "0" "validator passes on migrated scripts"
assert_contains "$allow_out" "0 host-fact re-derivation violations" "validator reports 0 violations on migrated scripts"

# 7. Validator catches seeded violations across all 4 rules
seeded_dir="${TMP_ROOT}/seeded"
mkdir -p "$seeded_dir"

cat >"${seeded_dir}/bad-uname.sh" <<'EOF'
#!/usr/bin/env bash
if [[ "$(uname -s)" == "Darwin" ]]; then backend="launchd"; fi
EOF

cat >"${seeded_dir}/bad-systemctl-status.sh" <<'EOF'
#!/usr/bin/env bash
if systemctl --user status foo.timer >/dev/null 2>&1; then
	true
fi
EOF

cat >"${seeded_dir}/bad-command-v-systemctl.sh" <<'EOF'
#!/usr/bin/env bash
if [[ "$backend" != "cron" ]] && command -v systemctl >/dev/null 2>&1; then
	true
fi
EOF

cat >"${seeded_dir}/bad-nix.sh" <<'EOF'
#!/usr/bin/env bash
if [[ "$resolved" == /nix/store/* ]]; then
	true
fi
EOF

cat >"${seeded_dir}/ok-diagnostics.sh" <<'EOF'
#!/usr/bin/env bash
# systemctl --user status foo.timer
echo "diagnose with: systemctl --user status foo.timer"
printf 'Hint: systemctl --user status %s\n' foo
> Use `systemctl --user status`
EOF

for case_spec in \
	"bad-uname.sh:scheduler-uname-rederivation" \
	"bad-systemctl-status.sh:scheduler-systemctl-status-probe" \
	"bad-command-v-systemctl.sh:scheduler-command-v-systemctl" \
	"bad-nix.sh:nix-store-rederivation"; do
	fname="${case_spec%%:*}"
	rule="${case_spec#*:}"
	rc=0
	out=$(bash "$VALIDATOR" --scan-files "${seeded_dir}/${fname}" 2>&1) || rc=$?
	assert_eq "$rc" "1" "validator exits 1 on ${fname}"
	assert_contains "$out" "[${rule}]" "validator reports rule ${rule} for ${fname}"
done

# 8. --no-exit-code advisory mode exits 0 even with violations
adv_rc=0
adv_out=$(bash "$VALIDATOR" --no-exit-code --scan-files "${seeded_dir}/bad-uname.sh" 2>&1) || adv_rc=$?
assert_eq "$adv_rc" "0" "validator --no-exit-code exits 0 on violation"
assert_contains "$adv_out" "scheduler-uname-rederivation" "validator --no-exit-code still reports violation"

# 9. Diagnostic/comment/markdown lines produce 0 false positives
diag_rc=0
diag_out=$(bash "$VALIDATOR" --scan-files "${seeded_dir}/ok-diagnostics.sh" 2>&1) || diag_rc=$?
assert_eq "$diag_rc" "0" "validator skips comments, echo/printf, and markdown docs"

printf '\n=== Summary: %d passed, %d failed ===\n' "$PASS_COUNT" "$FAIL_COUNT"
if [[ "$FAIL_COUNT" -gt 0 ]]; then
	exit 1
fi
exit 0
