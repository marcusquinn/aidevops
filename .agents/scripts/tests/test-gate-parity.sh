#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
#
# test-gate-parity.sh — assert every enforcement point consumes the shared gate
# definition and that fixture copy sets are derived, not hand-listed
# (t19516, GH#41328). Models .agents/scripts/shell-init-pattern-check.sh.
#
# Checks (no network, no toolchain beyond bash/grep/awk/sed):
#   1. Every gate has severity, scope and runtime fields.
#   2. Every registered `point` exists, calls gate-definition-helper.sh for its
#      gate (`get <gate> severity`) and carries no literal ShellCheck severity.
#   3. Every ShellCheck invocation in a workflow or non-test script is
#      registered as a point, exempt, or deferred entry.
#   4. Negative cases: the checker fails on an unregistered invocation, a point
#      that does not consume the definition, and a literal severity.
#   5. fixture-dependency-derive.sh: transitive closure, new-dependency pickup,
#      missing dependency named with its path, optional dependency as a note.
#   6. Converted fixtures contain no hand-maintained `cp "$REPO_ROOT/.agents/
#      scripts/<file>"` lines.
#
# Usage: bash .agents/scripts/tests/test-gate-parity.sh

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/../../.." && pwd)"
GATE_HELPER="$REPO_ROOT/.agents/scripts/gate-definition-helper.sh"
DERIVE_HELPER="$REPO_ROOT/.agents/scripts/fixture-dependency-derive.sh"
TEST_ROOT=""
TESTS_RUN=0
TESTS_FAILED=0

cleanup() {
	[[ -n "$TEST_ROOT" && -d "$TEST_ROOT" ]] && rm -rf "$TEST_ROOT"
	return 0
}
trap cleanup EXIT

pass() {
	local message="$1"
	TESTS_RUN=$((TESTS_RUN + 1))
	printf 'PASS: %s\n' "$message"
	return 0
}

fail() {
	local message="$1"
	TESTS_RUN=$((TESTS_RUN + 1))
	TESTS_FAILED=$((TESTS_FAILED + 1))
	printf 'FAIL: %s\n' "$message" >&2
	return 0
}

# --- Parity checker (root-parameterised so negative cases can use fixtures) ---

# Lines that run ShellCheck as a command (not comments, installs, probes or prose).
_SC_INVOKE_RE='(^|[[:space:]|;&(!])shellcheck[[:space:]]+(-[A-Za-z-]|"|\$|[A-Za-z0-9_.-]*/[A-Za-z0-9_./-]*|[A-Za-z0-9_.-]+\.sh)'

# Print line numbers invoking ShellCheck in a file.
_invocation_lines() {
	local file="$1"
	grep -nE "$_SC_INVOKE_RE" "$file" |
		grep -vE '^[0-9]+:[[:space:]]*#' |
		grep -vE '(echo|printf|print_[a-z]+)[[:space:]]' |
		grep -vE 'install|command -v|--version|disable=|shellcheck source=' || true
	return 0
}

# Print literal ShellCheck severities on invocation lines of a point file.
_literal_severity_lines() {
	local file="$1"
	_invocation_lines "$file" | grep -E '(--severity=(error|warning|info|style)|-S[[:space:]]+(error|warning|info|style))' || true
	return 0
}

# check_parity <root> <conf>: prints one ERROR line per violation; returns 1 on any.
check_parity() {
	local root="$1"
	local conf="$2"
	local errors=0 gate="" field="" rel="" file="" type=""
	local registered=$'\n'

	while IFS= read -r gate; do
		[[ -n "$gate" ]] || continue
		for field in severity scope runtime; do
			if ! awk -F'|' -v g="$gate" -v f="$field" '$1 == "gate" && $2 == g && $3 == f { found = 1 } END { exit found ? 0 : 1 }' "$conf"; then
				printf 'ERROR: gate %s is missing field %s\n' "$gate" "$field"
				errors=$((errors + 1))
			fi
		done
	done < <(awk -F'|' '$1 == "gate" { print $2 }' "$conf" | sort -u)

	while IFS='|' read -r type gate rel; do
		[[ "$type" == "point" ]] || continue
		registered="${registered}${rel}"$'\n'
		file="$root/$rel"
		if [[ ! -f "$file" ]]; then
			printf 'ERROR: enforcement point %s (gate %s) does not exist\n' "$rel" "$gate"
			errors=$((errors + 1))
			continue
		fi
		if ! grep -qF 'gate-definition-helper.sh' "$file"; then
			printf 'ERROR: %s enforces gate %s without gate-definition-helper.sh\n' "$rel" "$gate"
			errors=$((errors + 1))
			continue
		fi
		local reads=""
		reads=$(grep -E "get[[:space:]]+${gate}[[:space:]]+severity" "$file" | grep -vE '^[[:space:]]*#' || true)
		if [[ -z "$reads" ]]; then
			printf 'ERROR: %s does not read severity for gate %s from the shared definition\n' "$rel" "$gate"
			errors=$((errors + 1))
		fi
		if [[ -n "$(_literal_severity_lines "$file")" ]]; then
			printf 'ERROR: %s hard-codes a ShellCheck severity instead of the shared definition\n' "$rel"
			errors=$((errors + 1))
		fi
	done <"$conf"

	while IFS='|' read -r type rel _; do
		case "$type" in
		exempt | deferred)
			registered="${registered}${rel}"$'\n'
			if [[ ! -f "$root/$rel" ]]; then
				printf 'ERROR: %s entry %s does not exist (stale registration)\n' "$type" "$rel"
				errors=$((errors + 1))
			fi
			;;
		esac
	done <"$conf"

	while IFS= read -r file; do
		[[ -n "$file" ]] || continue
		rel="${file#"$root"/}"
		case "$registered" in
		*$'\n'"$rel"$'\n'*) continue ;;
		esac
		if [[ -n "$(_invocation_lines "$file")" ]]; then
			printf 'ERROR: %s invokes shellcheck but is not registered in gate-definitions.conf (point, exempt or deferred)\n' "$rel"
			errors=$((errors + 1))
		fi
	done < <(
		find "$root/.github/workflows" -maxdepth 1 -name '*.yml' 2>/dev/null | sort
		find "$root/.agents/scripts" -name '*.sh' -not -path '*/tests/*' -not -name 'test-*' 2>/dev/null | sort
	)

	[[ "$errors" -eq 0 ]] || return 1
	return 0
}

test_repo_parity() {
	local out=""
	if out=$(check_parity "$REPO_ROOT" "$REPO_ROOT/.agents/configs/gate-definitions.conf"); then
		pass "every enforcement point consumes the shared gate definition and all ShellCheck invocations are registered"
	else
		fail "gate parity violations:"
		printf '%s\n' "$out" >&2
	fi
	return 0
}

test_shared_values_unchanged() {
	local changed="" full=""
	changed=$(bash "$GATE_HELPER" get shellcheck-changed severity)
	full=$(bash "$GATE_HELPER" get shellcheck-full severity)
	if [[ "$changed" == "warning" ]]; then
		pass "release-preflight gate severity is unchanged (warning)"
	else
		fail "shellcheck-changed severity drifted: $changed"
	fi
	if [[ "$full" == "error" ]]; then
		pass "full-repository gate severity is unchanged (error)"
	else
		fail "shellcheck-full severity drifted: $full"
	fi
	return 0
}

# --- Negative fixtures ---

_write_negative_tree() {
	local root="$1"
	mkdir -p "$root/.github/workflows" "$root/.agents/scripts" "$root/.agents/configs"
	cat >"$root/.agents/configs/gate-definitions.conf" <<'CONF'
gate|g1|severity|warning
gate|g1|scope|files
gate|g1|runtime|shellcheck
point|g1|.agents/scripts/consumer.sh
CONF
	cat >"$root/.agents/scripts/consumer.sh" <<'SH'
#!/usr/bin/env bash
sev=$(bash "${SCRIPT_DIR}/gate-definition-helper.sh" get g1 severity)
shellcheck --severity="$sev" "$1"
SH
	return 0
}

test_negative_cases() {
	local root="$TEST_ROOT/neg" out="" conf=""
	_write_negative_tree "$root"
	conf="$root/.agents/configs/gate-definitions.conf"

	if check_parity "$root" "$conf" >/dev/null; then
		pass "negative fixture baseline is clean"
	else
		fail "negative fixture baseline should be clean"
	fi

	# shellcheck disable=SC2016  # fixture text, not an expansion
	printf '%s\n' '      - run: shellcheck -S error "$f"' >"$root/.github/workflows/rogue.yml"
	if out=$(check_parity "$root" "$conf"); then
		fail "unregistered workflow invocation was not detected"
	elif [[ "$out" == *"rogue.yml invokes shellcheck but is not registered"* ]]; then
		pass "unregistered ShellCheck invocation fails parity naming the file"
	else
		fail "unregistered invocation failed without naming the file: $out"
	fi
	rm -f "$root/.github/workflows/rogue.yml"

	# shellcheck disable=SC2016  # fixture text, not an expansion
	printf '#!/usr/bin/env bash\nshellcheck "$1"\n' >"$root/.agents/scripts/consumer.sh"
	if out=$(check_parity "$root" "$conf"); then
		fail "point without the shared definition was not detected"
	elif [[ "$out" == *"without gate-definition-helper.sh"* ]]; then
		pass "point that skips the shared definition fails parity"
	else
		fail "point without definition failed with unexpected output: $out"
	fi

	_write_negative_tree "$root"
	# shellcheck disable=SC2016  # fixture text, not an expansion
	printf '%s\n' 'shellcheck --severity=error "$1"' >>"$root/.agents/scripts/consumer.sh"
	if out=$(check_parity "$root" "$conf"); then
		fail "literal severity at a point was not detected"
	elif [[ "$out" == *"hard-codes a ShellCheck severity"* ]]; then
		pass "literal ShellCheck severity at a point fails parity"
	else
		fail "literal severity failed with unexpected output: $out"
	fi
	return 0
}

# --- Derivation ---

test_derivation() {
	local root="$TEST_ROOT/derive/scripts" out="" err=""
	mkdir -p "$root/lib" "$root/setup"
	cat >"$root/entry.sh" <<'SH'
#!/usr/bin/env bash
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$SCRIPT_DIR/dep-a.sh"
if [[ -r "$SCRIPT_DIR/optional-missing.sh" ]]; then
	source "$SCRIPT_DIR/optional-missing.sh"
fi
SH
	cat >"$root/dep-a.sh" <<'SH'
# shellcheck source=./lib/dep-b.sh
source "${BASH_SOURCE[0]%/*}/lib/dep-b.sh"
SH
	printf '# leaf\n' >"$root/lib/dep-b.sh"
	cat >"$root/setup/mod.sh" <<'SH'
source "${BASH_SOURCE[0]%/*}/../dep-a.sh"
SH

	out=$(bash "$DERIVE_HELPER" list --root "$root" entry.sh setup/mod.sh 2>/dev/null)
	if [[ "$out" == $'dep-a.sh\nentry.sh\nlib/dep-b.sh\nsetup/mod.sh' ]]; then
		pass "derivation returns the transitive source closure, relative to the root"
	else
		fail "unexpected closure: $out"
	fi

	printf '# new\n' >"$root/dep-new.sh"
	# shellcheck disable=SC2016  # fixture text, not an expansion
	printf 'source "$SCRIPT_DIR/dep-new.sh"\n' >>"$root/lib/dep-b.sh"
	out=$(bash "$DERIVE_HELPER" list --root "$root" entry.sh 2>/dev/null)
	if [[ "$out" == *"dep-new.sh"* ]]; then
		pass "a newly added sourced dependency enters the derived copy set"
	else
		fail "new dependency not derived: $out"
	fi

	# shellcheck disable=SC2016  # fixture text, not an expansion
	printf 'source "$SCRIPT_DIR/gone.sh"\n' >>"$root/lib/dep-b.sh"
	if err=$(bash "$DERIVE_HELPER" list --root "$root" entry.sh 2>&1 >/dev/null); then
		fail "derivation accepted a dependency that exists nowhere"
	elif [[ "$err" == *"missing dependency /gone.sh sourced at lib/dep-b.sh"* ]]; then
		pass "a missing dependency fails naming the dependency and its sourcing file"
	else
		fail "missing dependency error did not name the path: $err"
	fi

	local dest="$TEST_ROOT/derive/dest"
	sed -i.bak '/gone.sh/d' "$root/lib/dep-b.sh" && rm -f "$root/lib/dep-b.sh.bak"
	if bash "$DERIVE_HELPER" copy --root "$root" --dest "$dest" entry.sh >/dev/null 2>&1 &&
		[[ -f "$dest/lib/dep-b.sh" && -f "$dest/dep-new.sh" && -f "$dest/entry.sh" ]]; then
		pass "copy mode reproduces the closure under the destination"
	else
		fail "copy mode did not reproduce the closure"
	fi
	return 0
}

test_real_graph() {
	local out=""
	out=$(bash "$DERIVE_HELPER" list --root "$REPO_ROOT/.agents/scripts" pulse-lifecycle-helper.sh setup/modules/agent-runtime.sh 2>/dev/null)
	if [[ "$out" == *"launchd-domain-lib.sh"* ]]; then
		pass "real graph: launchd-domain-lib.sh (GH#41281/GH#41284 regression) is derived from pulse-lifecycle-helper.sh"
	else
		fail "launchd-domain-lib.sh missing from the derived closure: $out"
	fi
	return 0
}

# Converted fixtures must not regress to hand-maintained copy lists.
test_fixtures_converted() {
	local fixture="" hits="" bad=0
	for fixture in \
		.agents/scripts/tests/test-agent-deploy-pulse-runtime.sh \
		.agents/scripts/tests/test-plugin-subagent-index.sh \
		.agents/scripts/tests/test-agent-source-manifest-index.sh \
		.agents/scripts/tests/test-pulse-runtime-pin.sh \
		.agents/scripts/tests/test-team-interface-runtime-deps.sh \
		.agents/scripts/tests/test-plugin-source-trust.sh \
		.agents/scripts/tests/test-maintenance-repo-selection.sh \
		.agents/scripts/tests/test-full-loop-release-reconcile-discovery.sh \
		.agents/scripts/tests/test-autoagent-metric-helper.sh; do
		hits=$(grep -nE '^[[:space:]]*cp[[:space:]]+"?\$\{?REPO_ROOT\}?"?/\.agents/scripts/' "$REPO_ROOT/$fixture" |
			grep -vE '\.agents/scripts/(\.|aidevops-cli)' || true)
		if [[ -n "$hits" ]] && grep -qF 'fixture-copy-exempt:' "$REPO_ROOT/$fixture"; then
			printf 'NOTE: %s stays hand-listed (fixture-copy-exempt reason recorded in the file)\n' "$fixture"
		elif [[ -n "$hits" ]] && ! grep -qF 'fixture-dependency-derive.sh' "$REPO_ROOT/$fixture"; then
			printf 'FAIL: %s hand-lists copies without fixture-dependency-derive.sh:\n%s\n' "$fixture" "$hits" >&2
			bad=$((bad + 1))
		fi
	done
	fixture=.agents/plugins/opencode-aidevops/tests/test-oauth-pool-rotation-probe.mjs
	if ! grep -qF 'fixture-dependency-derive.sh' "$REPO_ROOT/$fixture"; then
		printf 'FAIL: %s does not derive its script copy set\n' "$fixture" >&2
		bad=$((bad + 1))
	fi
	if [[ "$bad" -eq 0 ]]; then
		pass "no fixture hand-lists script copies without deriving them"
	else
		fail "$bad fixture(s) hand-list script copies"
	fi
	return 0
}

main() {
	TEST_ROOT=$(mktemp -d "${TMPDIR:-/tmp}/gate-parity.XXXXXX") || return 1
	test_repo_parity
	test_shared_values_unchanged
	test_negative_cases
	test_derivation
	test_real_graph
	test_fixtures_converted
	printf '\n%d run, %d failed\n' "$TESTS_RUN" "$TESTS_FAILED"
	[[ "$TESTS_FAILED" -eq 0 ]] || return 1
	return 0
}

main "$@"
exit $?
