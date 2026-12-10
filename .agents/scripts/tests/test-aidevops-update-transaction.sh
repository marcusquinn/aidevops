#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn

set -euo pipefail

# Resolve native Git once from the system default PATH (portable to non-FHS
# hosts such as NixOS); fixtures must bypass the aidevops git wrapper.
TEST_NATIVE_GIT=$(command -p -v git) || {
	printf '%s\n' 'Native Git is unavailable on the system PATH' >&2
	exit 1
}
export TEST_NATIVE_GIT

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/../../.." && pwd)"
TEST_ROOT="$(mktemp -d)"
PASS_COUNT=0
FAIL_COUNT=0
trap 'rm -rf "$TEST_ROOT"' EXIT

pass() {
	local name="$1"
	printf 'PASS %s\n' "$name"
	PASS_COUNT=$((PASS_COUNT + 1))
	return 0
}

fail() {
	local name="$1"
	local detail="$2"
	printf 'FAIL %s: %s\n' "$name" "$detail" >&2
	FAIL_COUNT=$((FAIL_COUNT + 1))
	return 0
}

extract_function() {
	local function_name="$1"
	local output_file="$2"
	local source_file="${3:-$REPO_ROOT/aidevops.sh}"
	awk -v function_name="$function_name" '
		$0 ~ "^" function_name "\\(\\)[[:space:]]*\\{" { capturing = 1 }
		capturing {
			print
			line = $0
			open_count = gsub(/\{/, "", line)
			line = $0
			close_count = gsub(/\}/, "", line)
			depth += open_count - close_count
			if (depth == 0) exit
		}
	' "$source_file" >"$output_file"
	[[ -s "$output_file" ]]
	return 0
}

for function_name in _update_verify_deployment_state _update_wait_for_setup_handoff _run_update_setup_transaction _update_adopt_deployed_version _run_update_source_access_reconciliation _update_render_changelog _update_install_framework _update_existing_install _update_already_current _update_apply_remote _update_finish _update_start_pulse cmd_update; do
	extract_function "$function_name" "$TEST_ROOT/$function_name.sh"
	# shellcheck source=/dev/null
	source "$TEST_ROOT/$function_name.sh"
done
extract_function _update_reconcile_tabby_config "$TEST_ROOT/_update_reconcile_tabby_config.sh" \
	"$REPO_ROOT/.agents/scripts/aidevops-cli/aidevops-update-lib.sh"
# shellcheck source=/dev/null
source "$TEST_ROOT/_update_reconcile_tabby_config.sh"
extract_function _update_fetch_main "$TEST_ROOT/_update_fetch_main.sh" \
	"$REPO_ROOT/.agents/scripts/aidevops-cli/aidevops-update-lib.sh"
extract_function _update_canonical_has_untracked_only "$TEST_ROOT/_update_canonical_has_untracked_only.sh" \
	"$REPO_ROOT/.agents/scripts/aidevops-cli/aidevops-update-lib.sh"
# shellcheck source=/dev/null
source "$TEST_ROOT/_update_canonical_has_untracked_only.sh"
# shellcheck source=/dev/null
source "$TEST_ROOT/_update_fetch_main.sh"

extract_function _update_check_daemon_health "$TEST_ROOT/_update_check_daemon_health.sh" \
	"$REPO_ROOT/.agents/scripts/aidevops-cli/aidevops-update-lib.sh"
# shellcheck source=/dev/null
source "$TEST_ROOT/_update_check_daemon_health.sh"

source_access_reconciliation_body=$(declare -f _run_update_source_access_reconciliation)
if [[ "$source_access_reconciliation_body" == *"AIDEVOPS_SOURCE_ACCESS_INTERACTIVE=true"* ]] &&
	[[ "$source_access_reconciliation_body" == *"\"\$INSTALL_DIR/setup.sh\" --stage source-access"* ]] &&
	[[ "$source_access_reconciliation_body" == *"next interactive update will retry automatically"* ]] &&
	[[ "$source_access_reconciliation_body" != *"AIDEVOPS_DEFERRED_ACTION"* ]] &&
	[[ "$source_access_reconciliation_body" != *"sudo"* ]]; then
	pass "routine update automatically uses the privilege-safe source-access setup path"
else
	fail "routine update automatically uses the privilege-safe source-access setup path" \
		"source-access reconciliation does not own interactive repair and non-TTY retry behavior"
fi

print_error() {
	local message="$1"
	printf 'ERROR %s\n' "$message"
	return 0
}

print_info() {
	local message="$1"
	printf 'INFO %s\n' "$message"
	return 0
}

print_success() {
	local message="$1"
	printf 'SUCCESS %s\n' "$message"
	return 0
}

print_warning() {
	local message="$1"
	printf 'WARNING %s\n' "$message"
	return 0
}

VERIFY_RC=0
VERIFY_ERROR=""
VERIFY_REPO=""
VERIFY_SHA=""
VERIFY_ACTIVE_LINK=""
VERIFY_STAMP_FILE=""
stub_verify_aidevops_runtime_bundle_convergence() {
	local repo_dir="$1"
	local expected_sha="$2"
	local active_link="$3"
	local stamp_file="$4"
	VERIFY_REPO="$repo_dir"
	VERIFY_SHA="$expected_sha"
	VERIFY_ACTIVE_LINK="$active_link"
	VERIFY_STAMP_FILE="$stamp_file"
	if [[ "$VERIFY_RC" -ne 0 ]]; then
		print_error "$VERIFY_ERROR"
		return "$VERIFY_RC"
	fi
	return 0
}

verify_aidevops_runtime_bundle_convergence() {
	stub_verify_aidevops_runtime_bundle_convergence "$@"
	return $?
}

git() {
	local arg=""
	for arg in "$@"; do
		if [[ "$arg" == "fetch" || "$arg" == "merge" ]]; then
			printf 'BLOCKED by canonical Git guard: canonical mutation via git %s\n' "$arg" >&2
			return 42
		fi
	done
	"$TEST_NATIVE_GIT" "$@"
	return $?
}

INSTALL_DIR="$TEST_ROOT/repo"
HOME="$TEST_ROOT/home"
_AIDEVOPS_REAL_HOME="$HOME"
AGENTS_DIR="$HOME/.aidevops/agents"
mkdir -p "$INSTALL_DIR" "$HOME/.aidevops/agents"
printf '1.0.0\n' >"$INSTALL_DIR/VERSION"
printf '1.0.0\n' >"$HOME/.aidevops/agents/VERSION"

TABBY_TEST_CONFIG="$TEST_ROOT/tabby-config.yaml"
TABBY_SYNC_RECEIPT="$TEST_ROOT/tabby-sync-receipt"
mkdir -p "$HOME/.aidevops/agents/scripts" "$HOME/.config/aidevops"
printf 'profiles: []\n  - name: malformed\n' >"$TABBY_TEST_CONFIG"
printf '{}\n' >"$HOME/.config/aidevops/repos.json"
cat >"$HOME/.aidevops/agents/scripts/tabby-helper.sh" <<'EOF'
#!/usr/bin/env bash
printf '%s|%s\n' "${1:-}" "${TABBY_CONFIG:-}" >>"$TABBY_SYNC_RECEIPT"
exit "${TABBY_SYNC_RC:-0}"
EOF
chmod +x "$HOME/.aidevops/agents/scripts/tabby-helper.sh"
export TABBY_SYNC_RECEIPT

TABBY_CONFIG="$TABBY_TEST_CONFIG"
if tabby_success_output=$(_update_reconcile_tabby_config) &&
	grep -q "^sync|${TABBY_TEST_CONFIG}$" "$TABBY_SYNC_RECEIPT" &&
	[[ "$tabby_success_output" == *"Tabby configuration reconciled and verified"* ]]; then
	pass "routine update invokes deployed Tabby reconciliation for an existing config"
else
	fail "routine update invokes deployed Tabby reconciliation for an existing config" \
		"sync receipt missing"
fi

rm -f "$TABBY_TEST_CONFIG"
tabby_calls_before=$(wc -l <"$TABBY_SYNC_RECEIPT")
if _update_reconcile_tabby_config >/dev/null &&
	[[ "$(wc -l <"$TABBY_SYNC_RECEIPT")" -eq "$tabby_calls_before" ]]; then
	pass "routine update skips Tabby reconciliation when no config exists"
else
	fail "routine update skips Tabby reconciliation when no config exists" \
		"deployed helper was invoked without a config"
fi

printf 'profiles: []\n  - name: malformed\n' >"$TABBY_TEST_CONFIG"
TABBY_SYNC_RC=19
export TABBY_SYNC_RC
if tabby_failure_output=$(_update_reconcile_tabby_config) &&
	[[ "$tabby_failure_output" == *"Tabby configuration was not changed"* ]]; then
	pass "Tabby reconciliation failure warns without failing the framework update"
else
	fail "Tabby reconciliation failure warns without failing the framework update" \
		"$tabby_failure_output"
fi
unset TABBY_CONFIG TABBY_SYNC_RC

SETUP_RC=0
SETUP_SHA=""
_run_update_setup() {
	local output_mode="$1"
	: "$output_mode"
	if [[ "$SETUP_RC" -ne 0 ]]; then
		return "$SETUP_RC"
	fi
	if [[ -n "$SETUP_SHA" ]]; then
		printf '%s\n' "$SETUP_SHA" >"$HOME/.aidevops/.deployed-sha"
	fi
	return 0
}

check_setup_handoff_command() (
	local owner_command="$1" expected_rc="$2"
	local AIDEVOPS_SETUP_LOCK_DIR="$TEST_ROOT/handoff-lock" actual_rc=0
	mkdir -p "$AIDEVOPS_SETUP_LOCK_DIR"
	printf '12345\n' >"$AIDEVOPS_SETUP_LOCK_DIR/owner.pid"
	printf '200\n' >"$AIDEVOPS_SETUP_LOCK_DIR/started_at_epoch"
	printf '%s\n' "$owner_command" >"$AIDEVOPS_SETUP_LOCK_DIR/command"
	# Model a finished owner without signaling any real process.
	kill() { return 1; }
	_update_wait_for_setup_handoff expected-sha 100 || actual_rc=$?
	[[ "$actual_rc" -eq "$expected_rc" ]] || return 1
	return 0
)

if check_setup_handoff_command $'setup.sh --stage\nai-session' 0 &&
	check_setup_handoff_command 'setup.sh --stage ai-session' 0 &&
	check_setup_handoff_command $'setup.sh --non-interactive\n--stage\nai-session' 0 &&
	check_setup_handoff_command $'setup.sh --stage\nsource-access' 1 &&
	check_setup_handoff_command $'setup.sh --stage\nai-session\n--stage\nsource-access' 1 &&
	check_setup_handoff_command $'setup.sh --stage\nsource-access\n--stage\nai-session' 0 &&
	check_setup_handoff_command $'setup.sh --stage\nai-session\n--stage' 1; then
	pass "setup handoff reads multiline commands and preserves last-stage validation"
else
	fail "setup handoff reads multiline commands and preserves last-stage validation" \
		"owner command parsing accepted an ineligible stage or rejected ai-session"
fi

SETUP_RC=23
if failure_output=$(_run_update_setup_transaction compact expected-sha); then
	fail "setup failure returns nonzero" "unexpected success"
elif [[ "$failure_output" == *"setup exited with code 23"* ]]; then
	pass "setup failure emits explicit deployment receipt"
else
	fail "setup failure emits explicit deployment receipt" "$failure_output"
fi

SETUP_RC=0
SETUP_SHA="stale-sha"
VERIFY_RC=1
VERIFY_ERROR="Runtime bundle convergence failed: deployed SHA stale-sha does not match release commit expected-sha"
if stale_output=$(_run_update_setup_transaction compact expected-sha); then
	fail "stale activated SHA returns nonzero" "unexpected success"
elif [[ "$stale_output" == *"does not match release commit"* ]]; then
	pass "equal versions cannot hide stale activated SHA"
else
	fail "equal versions cannot hide stale activated SHA" "$stale_output"
fi

SETUP_SHA="expected-sha"
VERIFY_RC=0
if _run_update_setup_transaction compact expected-sha >/dev/null; then
	pass "matching version and activated SHA succeed"
else
	fail "matching version and activated SHA succeed" "transaction failed"
fi
if [[ "$VERIFY_REPO" == "$INSTALL_DIR" &&
	"$VERIFY_SHA" == "expected-sha" &&
	"$VERIFY_ACTIVE_LINK" == "$HOME/.aidevops/agents" &&
	"$VERIFY_STAMP_FILE" == "$HOME/.aidevops/.deployed-sha" ]]; then
	pass "updater delegates verification to the stable active deployment"
else
	fail "updater delegates verification to the stable active deployment" \
		"repo=$VERIFY_REPO sha=$VERIFY_SHA active=$VERIFY_ACTIVE_LINK stamp=$VERIFY_STAMP_FILE"
fi

# Exercise the production same-version branch and transaction together. All Git,
# stamps and activation stubs stay in the disposable fixture (GH#36372).
run_lifecycle_only_update_test() (
	INSTALL_DIR="$TEST_ROOT/lifecycle-repo"
	"$TEST_NATIVE_GIT" init -q "$INSTALL_DIR"
	"$TEST_NATIVE_GIT" -C "$INSTALL_DIR" config user.name Test
	"$TEST_NATIVE_GIT" -C "$INSTALL_DIR" config user.email test@test.local
	"$TEST_NATIVE_GIT" -C "$INSTALL_DIR" config commit.gpgsign false
	mkdir -p "$INSTALL_DIR/.agents/worker-lifecycle"
	printf '1.0.0\n' >"$INSTALL_DIR/VERSION"
	printf 'SCHEMA_VERSION = 1\n' >"$INSTALL_DIR/.agents/worker-lifecycle/registry.py"
	"$TEST_NATIVE_GIT" -C "$INSTALL_DIR" add -A
	"$TEST_NATIVE_GIT" -C "$INSTALL_DIR" commit -qm baseline
	baseline_sha=$("$TEST_NATIVE_GIT" -C "$INSTALL_DIR" rev-parse HEAD)
	printf 'SCHEMA_VERSION = 2\n' >"$INSTALL_DIR/.agents/worker-lifecycle/registry.py"
	"$TEST_NATIVE_GIT" -C "$INSTALL_DIR" add -A
	"$TEST_NATIVE_GIT" -C "$INSTALL_DIR" commit -qm lifecycle
	lifecycle_sha=$("$TEST_NATIVE_GIT" -C "$INSTALL_DIR" rev-parse HEAD)
	_update_repo_verify_files_changed() { return 1; }
	_update_check_workflow_drift() { return 0; }
	printf '%s\n' "$baseline_sha" >"$HOME/.aidevops/.deployed-sha"
	SETUP_SHA="$lifecycle_sha"
	VERIFY_SHA=""
	_update_already_current "$lifecycle_sha" compact || return 1
	[[ "$VERIFY_SHA" == "$lifecycle_sha" ]] || return 1
	[[ "$(<"$HOME/.aidevops/.deployed-sha")" == "$lifecycle_sha" ]] || return 1

	# Equal SHA and docs-only drift must not call setup or verification.
	SETUP_SHA=unexpected
	VERIFY_SHA=""
	_update_already_current "$lifecycle_sha" compact || return 1
	printf '# documentation\n' >"$INSTALL_DIR/README.md"
	"$TEST_NATIVE_GIT" -C "$INSTALL_DIR" add -A
	"$TEST_NATIVE_GIT" -C "$INSTALL_DIR" commit -qm docs
	docs_sha=$("$TEST_NATIVE_GIT" -C "$INSTALL_DIR" rev-parse HEAD)
	_update_already_current "$docs_sha" compact || return 1
	[[ -z "$VERIFY_SHA" ]] || return 1
	[[ "$(<"$HOME/.aidevops/.deployed-sha")" == "$lifecycle_sha" ]] || return 1

	# Setup success cannot hide failed activated-bundle verification.
	# Activate the candidate, not the baseline: this checks error propagation,
	# not rollback (the setup stub only writes a stamp and has no active link).
	printf '%s\n' "$baseline_sha" >"$HOME/.aidevops/.deployed-sha"
	SETUP_SHA="$lifecycle_sha"
	VERIFY_RC=1
	VERIFY_ERROR="stale activated bundle"
	if _update_already_current "$lifecycle_sha" compact; then return 1; fi
	[[ "$VERIFY_SHA" == "$lifecycle_sha" ]] || return 1

	# Exercise the real caller under suppressed errexit, as in the install path.
	# Keep fetching local and make both hashes equal without touching a remote.
	"$TEST_NATIVE_GIT" -C "$INSTALL_DIR" branch -M main
	"$TEST_NATIVE_GIT" -C "$INSTALL_DIR" update-ref refs/remotes/origin/main "$docs_sha"
	_update_fetch_main() { return 0; }
	printf '%s\n' "$baseline_sha" >"$HOME/.aidevops/.deployed-sha"
	SETUP_SHA="$docs_sha"
	VERIFY_SHA=""
	if _update_existing_install 1.0.0 compact; then return 1; fi
	[[ "$VERIFY_SHA" == "$docs_sha" ]] || return 1

	# Setup failure must also propagate without reaching bundle verification.
	printf '%s\n' "$baseline_sha" >"$HOME/.aidevops/.deployed-sha"
	SETUP_RC=23
	VERIFY_RC=0
	VERIFY_SHA=""
	if _update_existing_install 1.0.0 compact; then return 1; fi
	[[ -z "$VERIFY_SHA" ]] || return 1

	SETUP_RC=0
	_update_existing_install 1.0.0 compact || return 1
	[[ "$VERIFY_SHA" == "$docs_sha" ]] || return 1
	[[ "$(<"$HOME/.aidevops/.deployed-sha")" == "$docs_sha" ]] || return 1

	# New-commit path: setup failure must propagate (GH#40333), success must not.
	_update_render_changelog() { return 0; }
	_update_verify_signature() { return 0; }
	get_version() { printf '1.0.1\n'; }
	printf '# next\n' >"$INSTALL_DIR/NEXT.md"
	"$TEST_NATIVE_GIT" -C "$INSTALL_DIR" add -A
	"$TEST_NATIVE_GIT" -C "$INSTALL_DIR" commit -qm next
	next_sha=$("$TEST_NATIVE_GIT" -C "$INSTALL_DIR" rev-parse HEAD)
	# The audited fetch step fast-forwards the checkout in production; model it.
	_AIDEVOPS_UPDATE_CANONICAL_FAST_FORWARDED=true
	_update_fetch_main() {
		"$TEST_NATIVE_GIT" -C "$INSTALL_DIR" update-ref refs/remotes/origin/main "$next_sha"
		"$TEST_NATIVE_GIT" -C "$INSTALL_DIR" reset -q --hard "$next_sha"
		return 0
	}
	"$TEST_NATIVE_GIT" -C "$INSTALL_DIR" reset -q --hard "$docs_sha"
	SETUP_RC=23
	SETUP_SHA="$next_sha"
	if _update_existing_install 1.0.0 compact; then return 1; fi
	"$TEST_NATIVE_GIT" -C "$INSTALL_DIR" reset -q --hard "$docs_sha"
	SETUP_RC=0
	_update_existing_install 1.0.0 compact || return 1
	[[ "$(<"$HOME/.aidevops/.deployed-sha")" == "$next_sha" ]] || return 1
	return 0
)
if run_lifecycle_only_update_test; then
	pass "lifecycle-only drift uses verified transaction, skips no-ops, and propagates verification failure"
else
	fail "lifecycle-only drift uses verified transaction, skips no-ops, and propagates verification failure" \
		"same-version transaction, verification, or stamp mismatch"
fi

# Replace the transaction stub with the authoritative implementation and model
# the production launcher: the parent stays pinned to OLD while setup switches
# the stable activation link to NEW.
# shellcheck source=../runtime-bundle-verifier.sh
source "$REPO_ROOT/.agents/scripts/runtime-bundle-verifier.sh"
VERIFY_FIXTURE_REPO="$TEST_ROOT/verifier-repo"
VERIFY_FIXTURE_HOME="$TEST_ROOT/verifier-home"
VERIFY_OLD_ROOT="$VERIFY_FIXTURE_HOME/.aidevops/runtime-bundles/0.9.0-old-fixture/agents"
mkdir -p "$VERIFY_FIXTURE_REPO/.agents/scripts/setup/modules" "$VERIFY_OLD_ROOT"
"$TEST_NATIVE_GIT" init -q -b main "$VERIFY_FIXTURE_REPO"
"$TEST_NATIVE_GIT" -C "$VERIFY_FIXTURE_REPO" config user.email test@example.invalid
"$TEST_NATIVE_GIT" -C "$VERIFY_FIXTURE_REPO" config user.name Test
printf '1.0.0\n' >"$VERIFY_FIXTURE_REPO/VERSION"
printf '#!/usr/bin/env bash\n' >"$VERIFY_FIXTURE_REPO/aidevops.sh"
printf 'release helper\n' >"$VERIFY_FIXTURE_REPO/.agents/scripts/version-manager-release.sh"
printf 'deploy helper\n' >"$VERIFY_FIXTURE_REPO/.agents/scripts/deploy-agents-on-merge.sh"
printf 'manifest helper\n' >"$VERIFY_FIXTURE_REPO/.agents/scripts/runtime-bundle-manifest.sh"
printf 'verifier helper\n' >"$VERIFY_FIXTURE_REPO/.agents/scripts/runtime-bundle-verifier.sh"
printf 'agent deploy helper\n' >"$VERIFY_FIXTURE_REPO/.agents/scripts/setup/modules/agent-deploy.sh"
"$TEST_NATIVE_GIT" -C "$VERIFY_FIXTURE_REPO" add .
"$TEST_NATIVE_GIT" -C "$VERIFY_FIXTURE_REPO" commit -qm "fixture"
VERIFY_FIXTURE_SHA=$("$TEST_NATIVE_GIT" -C "$VERIFY_FIXTURE_REPO" rev-parse HEAD)
VERIFY_BUNDLE_ID="1.0.0-${VERIFY_FIXTURE_SHA:0:12}-fixture"
VERIFY_NEW_ROOT="$VERIFY_FIXTURE_HOME/.aidevops/runtime-bundles/$VERIFY_BUNDLE_ID/agents"
mkdir -p "$VERIFY_NEW_ROOT/scripts/setup/modules"
cp "$VERIFY_FIXTURE_REPO/aidevops.sh" "$VERIFY_NEW_ROOT/aidevops.sh"
cp "$VERIFY_FIXTURE_REPO/.agents/scripts/version-manager-release.sh" "$VERIFY_NEW_ROOT/scripts/version-manager-release.sh"
cp "$VERIFY_FIXTURE_REPO/.agents/scripts/deploy-agents-on-merge.sh" "$VERIFY_NEW_ROOT/scripts/deploy-agents-on-merge.sh"
cp "$VERIFY_FIXTURE_REPO/.agents/scripts/runtime-bundle-manifest.sh" "$VERIFY_NEW_ROOT/scripts/runtime-bundle-manifest.sh"
cp "$VERIFY_FIXTURE_REPO/.agents/scripts/runtime-bundle-verifier.sh" "$VERIFY_NEW_ROOT/scripts/runtime-bundle-verifier.sh"
cp "$VERIFY_FIXTURE_REPO/.agents/scripts/setup/modules/agent-deploy.sh" "$VERIFY_NEW_ROOT/scripts/setup/modules/agent-deploy.sh"
cp "$VERIFY_FIXTURE_REPO/VERSION" "$VERIFY_NEW_ROOT/VERSION"
VERIFY_CLI_SHA=$(_runtime_bundle_verify_sha256_file "$VERIFY_NEW_ROOT/aidevops.sh")
{
	printf 'schema=1\n'
	printf 'status=validated\n'
	printf 'bundle_id=%s\n' "$VERIFY_BUNDLE_ID"
	printf 'framework_version=1.0.0\n'
	printf 'git_sha=%s\n' "$VERIFY_FIXTURE_SHA"
	printf 'cli_sha256=%s\n' "$VERIFY_CLI_SHA"
} >"$VERIFY_NEW_ROOT/.bundle-manifest"
printf '0.9.0\n' >"$VERIFY_OLD_ROOT/VERSION"
ln -s "$VERIFY_OLD_ROOT" "$VERIFY_FIXTURE_HOME/.aidevops/agents"
printf '%s\n' "$VERIFY_FIXTURE_SHA" >"$VERIFY_FIXTURE_HOME/.aidevops/.deployed-sha"
VERIFY_LINK_TMP="$VERIFY_FIXTURE_HOME/.aidevops/agents.next"
ln -s "$VERIFY_NEW_ROOT" "$VERIFY_LINK_TMP"
if [[ "$(uname -s)" == "Darwin" ]]; then
	mv -f -h "$VERIFY_LINK_TMP" "$VERIFY_FIXTURE_HOME/.aidevops/agents"
else
	mv -Tf "$VERIFY_LINK_TMP" "$VERIFY_FIXTURE_HOME/.aidevops/agents"
fi

INSTALL_DIR="$VERIFY_FIXTURE_REPO"
HOME="$VERIFY_FIXTURE_HOME"
_AIDEVOPS_REAL_HOME="$VERIFY_FIXTURE_HOME"
AGENTS_DIR="$VERIFY_OLD_ROOT"
if _update_verify_deployment_state "$VERIFY_FIXTURE_SHA" >/dev/null &&
	[[ "$(tr -d '[:space:]' <"$AGENTS_DIR/VERSION")" == "0.9.0" ]] &&
	[[ "$(tr -d '[:space:]' <"$HOME/.aidevops/agents/VERSION")" == "1.0.0" ]]; then
	pass "parent verifies NEW through the stable link while remaining pinned to OLD"
else
	fail "parent verifies NEW through the stable link while remaining pinned to OLD" "verification failed"
fi

rm -f "$HOME/.aidevops/agents"
ln -s "$VERIFY_OLD_ROOT" "$HOME/.aidevops/agents"
if stale_link_output=$(_update_verify_deployment_state "$VERIFY_FIXTURE_SHA" 2>&1); then
	fail "authoritative updater verification rejects a stale active link" "unexpected success"
elif [[ "$stale_link_output" == *"active bundle manifest is missing"* ]]; then
	pass "authoritative updater verification rejects a stale active link"
else
	fail "authoritative updater verification rejects a stale active link" "$stale_link_output"
fi
rm -f "$HOME/.aidevops/agents"
ln -s "$VERIFY_NEW_ROOT" "$HOME/.aidevops/agents"

printf 'stale-sha\n' >"$HOME/.aidevops/.deployed-sha"
if stale_stamp_output=$(_update_verify_deployment_state "$VERIFY_FIXTURE_SHA" 2>&1); then
	fail "authoritative updater verification rejects a stale deployment stamp" "unexpected success"
elif [[ "$stale_stamp_output" == *"deployed SHA stale-sha does not match release commit"* ]]; then
	pass "authoritative updater verification rejects a stale deployment stamp"
else
	fail "authoritative updater verification rejects a stale deployment stamp" "$stale_stamp_output"
fi

HOME="$TEST_ROOT/home"
_AIDEVOPS_REAL_HOME="$HOME"
INSTALL_DIR="$TEST_ROOT/repo"
AGENTS_DIR="$HOME/.aidevops/agents"
verify_aidevops_runtime_bundle_convergence() {
	stub_verify_aidevops_runtime_bundle_convergence "$@"
	return $?
}

"$TEST_NATIVE_GIT" init -q -b main "$INSTALL_DIR"
"$TEST_NATIVE_GIT" -C "$INSTALL_DIR" config user.email test@example.invalid
"$TEST_NATIVE_GIT" -C "$INSTALL_DIR" config user.name Test
printf '0\n' >"$INSTALL_DIR/change.txt"
"$TEST_NATIVE_GIT" -C "$INSTALL_DIR" add change.txt VERSION
"$TEST_NATIVE_GIT" -C "$INSTALL_DIR" commit -qm "initial"
OLD_SHA=$("$TEST_NATIVE_GIT" -C "$INSTALL_DIR" rev-parse HEAD)

if _update_render_changelog "$OLD_SHA" "$OLD_SHA" 1.0.0 >/dev/null; then
	pass "empty changelog range is non-fatal"
else
	fail "empty changelog range is non-fatal" "renderer returned nonzero"
fi

for commit_number in $(seq 1 25); do
	printf '%s\n' "$commit_number" >"$INSTALL_DIR/change.txt"
	"$TEST_NATIVE_GIT" -C "$INSTALL_DIR" commit -am "t$commit_number: task-prefixed change" -q
done
NEW_SHA=$("$TEST_NATIVE_GIT" -C "$INSTALL_DIR" rev-parse HEAD)
if changelog_output=$(_update_render_changelog "$OLD_SHA" "$NEW_SHA" 1.0.0) &&
	[[ "$changelog_output" == *"t25: task-prefixed change"* ]] &&
	[[ "$changelog_output" == *"... and more"* ]]; then
	pass "bounded changelog accepts task-prefixed subjects without SIGPIPE"
else
	fail "bounded changelog accepts task-prefixed subjects without SIGPIPE" "$changelog_output"
fi

print_header() {
	local message="$1"
	printf 'HEADER %s\n' "$message"
	return 0
}

print_warning() {
	local message="$1"
	printf 'WARN %s\n' "$message"
	return 0
}

print_success() {
	local message="$1"
	printf 'OK %s\n' "$message"
	return 0
}

get_version() {
	cat "$INSTALL_DIR/VERSION"
	return 0
}

check_dir() {
	local path="$1"
	if [[ -d "$path" ]]; then
		return 0
	fi
	return 1
}

_update_repo_verify_files_changed() { return 1; }
_update_check_workflow_drift() { return 0; }
_update_verify_signature() { return 0; }
_update_fresh_install() { return 0; }
UPDATE_ENVIRONMENT_RECEIPTS=""
_update_sync_projects() {
	local skip="$1"
	local version="$2"
	: "$skip" "$version"
	UPDATE_ENVIRONMENT_RECEIPTS+="${EDITOR}|${VISUAL}|${GIT_EDITOR}|${GIT_SEQUENCE_EDITOR}|${GIT_PAGER}|${PAGER}|${GIT_TERMINAL_PROMPT}"$'\n'
	return 0
}
_update_reconcile_repo_verify() { return 0; }
_update_check_homebrew() { return 0; }
_update_check_planning() { return 0; }
_update_check_tools() { return 0; }
_update_sweep_opencode_symlinks() { return 0; }
_update_check_setsid() { return 0; }
_migrate_settings_supervisor_to_orchestration() { return 0; }

INTEGRATION_REMOTE="$TEST_ROOT/integration.git"
INTEGRATION_REPO="$TEST_ROOT/integration-repo"
INTEGRATION_PEER="$TEST_ROOT/integration-peer"
REAL_HELPER_REPO="$TEST_ROOT/real-helper-repo"
SETUP_CALLS="$TEST_ROOT/setup-calls"
CANONICAL_HELPER_CALLS="$TEST_ROOT/canonical-helper-calls"
UPDATE_HELPER_DIR="$TEST_ROOT/update-helper"
"$TEST_NATIVE_GIT" init -q --bare -b main "$INTEGRATION_REMOTE"
"$TEST_NATIVE_GIT" init -q -b main "$INTEGRATION_REPO"
"$TEST_NATIVE_GIT" -C "$INTEGRATION_REPO" config user.email test@example.invalid
"$TEST_NATIVE_GIT" -C "$INTEGRATION_REPO" config user.name Test
printf '1.0.0\n' >"$INTEGRATION_REPO/VERSION"
printf 'base\n' >"$INTEGRATION_REPO/runtime.txt"
"$TEST_NATIVE_GIT" -C "$INTEGRATION_REPO" add VERSION runtime.txt
"$TEST_NATIVE_GIT" -C "$INTEGRATION_REPO" commit -qm "initial"
"$TEST_NATIVE_GIT" -C "$INTEGRATION_REPO" remote add origin "$INTEGRATION_REMOTE"
"$TEST_NATIVE_GIT" -C "$INTEGRATION_REPO" push -qu origin main
BASE_SHA=$("$TEST_NATIVE_GIT" -C "$INTEGRATION_REPO" rev-parse HEAD)
"$TEST_NATIVE_GIT" clone -q "$INTEGRATION_REMOTE" "$INTEGRATION_PEER"
"$TEST_NATIVE_GIT" -C "$INTEGRATION_PEER" config user.email test@example.invalid
"$TEST_NATIVE_GIT" -C "$INTEGRATION_PEER" config user.name Test
printf 'updated\n' >"$INTEGRATION_PEER/runtime.txt"
"$TEST_NATIVE_GIT" -C "$INTEGRATION_PEER" commit -am "t18162: task-prefixed update" -q
"$TEST_NATIVE_GIT" -C "$INTEGRATION_PEER" push -q origin main
REMOTE_SHA=$("$TEST_NATIVE_GIT" -C "$INTEGRATION_PEER" rev-parse HEAD)

"$TEST_NATIVE_GIT" clone -q "$INTEGRATION_REMOTE" "$REAL_HELPER_REPO"
"$TEST_NATIVE_GIT" -C "$REAL_HELPER_REPO" reset -q --hard "$BASE_SHA"
"$TEST_NATIVE_GIT" -C "$INTEGRATION_PEER" tag -a v1.0.0 -m "release 1.0.0"
"$TEST_NATIVE_GIT" -C "$INTEGRATION_PEER" push -q origin refs/tags/v1.0.0
RELEASE_TAG_OBJECT=$("$TEST_NATIVE_GIT" -C "$INTEGRATION_REMOTE" rev-parse refs/tags/v1.0.0)
FRAMEWORK_URL="https://github.com/marcusquinn/aidevops.git"
FRAMEWORK_SSH_URL="ssh://git@github.com/marcusquinn/aidevops.git"
"$TEST_NATIVE_GIT" -C "$REAL_HELPER_REPO" config "url.${INTEGRATION_REMOTE}.insteadOf" "$FRAMEWORK_URL"
"$TEST_NATIVE_GIT" -C "$REAL_HELPER_REPO" config --add "url.${INTEGRATION_REMOTE}.insteadOf" "$FRAMEWORK_SSH_URL"
"$TEST_NATIVE_GIT" -C "$REAL_HELPER_REPO" remote set-url origin "$FRAMEWORK_URL"
"$TEST_NATIVE_GIT" -C "$REAL_HELPER_REPO" remote add official-ssh "$FRAMEWORK_SSH_URL"
"$TEST_NATIVE_GIT" -C "$REAL_HELPER_REPO" remote set-head origin main
INSTALL_DIR="$REAL_HELPER_REPO"
_AIDEVOPS_UPDATE_HELPER_DIR="$REPO_ROOT/.agents/scripts"
if AIDEVOPS_REPOS_CONFIG="$TEST_ROOT/missing-repos.json" AIDEVOPS_REAL_GIT_BIN="$TEST_NATIVE_GIT" \
	_update_fetch_main main &&
	[[ "$("$TEST_NATIVE_GIT" -C "$REAL_HELPER_REPO" rev-parse HEAD)" == "$REMOTE_SHA" ]] &&
	[[ "$("$TEST_NATIVE_GIT" -C "$REAL_HELPER_REPO" rev-parse refs/remotes/origin/main)" == "$REMOTE_SHA" ]] &&
	[[ "$("$TEST_NATIVE_GIT" -C "$REAL_HELPER_REPO" rev-parse refs/tags/v1.0.0)" == "$RELEASE_TAG_OBJECT" ]] &&
	! "$TEST_NATIVE_GIT" -C "$REAL_HELPER_REPO" show-ref --verify --quiet refs/remotes/official-ssh/main &&
	grep -q '"reason":"aidevops-update"' \
		"$HOME/.aidevops/logs/canonical-recovery-audit.jsonl" &&
	grep -q '"expected_slug":"marcusquinn/aidevops"' \
		"$HOME/.aidevops/logs/canonical-recovery-audit.jsonl" &&
	grep -q '"remote":"origin"' \
		"$HOME/.aidevops/logs/canonical-recovery-audit.jsonl"; then
	pass "framework update prefers origin among equivalent official aliases"
else
	fail "framework update prefers origin among equivalent official aliases" \
		"deterministic official identity did not reach the remote tip"
fi

"$TEST_NATIVE_GIT" -C "$REAL_HELPER_REPO" reset -q --hard "$BASE_SHA"
"$TEST_NATIVE_GIT" -C "$REAL_HELPER_REPO" remote remove origin
"$TEST_NATIVE_GIT" -C "$REAL_HELPER_REPO" remote remove official-ssh
"$TEST_NATIVE_GIT" -C "$REAL_HELPER_REPO" remote add zeta-official "$FRAMEWORK_SSH_URL"
"$TEST_NATIVE_GIT" -C "$REAL_HELPER_REPO" remote add alpha-official "$FRAMEWORK_URL"
"$TEST_NATIVE_GIT" -C "$REAL_HELPER_REPO" symbolic-ref \
	refs/remotes/alpha-official/HEAD refs/remotes/alpha-official/main
"$TEST_NATIVE_GIT" -C "$REAL_HELPER_REPO" symbolic-ref \
	refs/remotes/zeta-official/HEAD refs/remotes/zeta-official/main
if AIDEVOPS_REPOS_CONFIG="$TEST_ROOT/missing-repos.json" AIDEVOPS_REAL_GIT_BIN="$TEST_NATIVE_GIT" \
	_update_fetch_main main &&
	[[ "$("$TEST_NATIVE_GIT" -C "$REAL_HELPER_REPO" rev-parse HEAD)" == "$REMOTE_SHA" ]] &&
	[[ "$("$TEST_NATIVE_GIT" -C "$REAL_HELPER_REPO" rev-parse refs/remotes/alpha-official/main)" == "$REMOTE_SHA" ]] &&
	! "$TEST_NATIVE_GIT" -C "$REAL_HELPER_REPO" show-ref --verify --quiet refs/remotes/zeta-official/main &&
	grep -q '"remote":"alpha-official"' \
		"$HOME/.aidevops/logs/canonical-recovery-audit.jsonl"; then
	pass "framework update selects the first C-locale alias without origin"
else
	fail "framework update selects the first C-locale alias without origin" \
		"equivalent aliases were not selected deterministically"
fi

mkdir -p "$UPDATE_HELPER_DIR"
cat >"$UPDATE_HELPER_DIR/canonical-recovery-helper.sh" <<'EOF'
#!/usr/bin/env bash
# Supports: sync-mirror --repo PATH --reason aidevops-update
set -euo pipefail
printf '%s\n' "$*" >>"$CANONICAL_HELPER_CALLS"
command_name="$1"
shift
repo=""
branch=""
while [[ $# -gt 0 ]]; do
	case "$1" in
	--repo) repo="$2"; shift 2 ;;
	--branch) branch="$2"; shift 2 ;;
	*) shift ;;
	esac
	done
if [[ "$command_name" == "sync-mirror" ]]; then
	branch="main"
	mkdir -p "$HOME/untracked-update-backup"
	while IFS= read -r untracked_path; do
		[[ -n "$untracked_path" ]] || continue
	cp "$repo/$untracked_path" "$HOME/untracked-update-backup/${untracked_path##*/}"
	rm "$repo/$untracked_path"
	done < <("$TEST_NATIVE_GIT" -C "$repo" ls-files --others --exclude-standard)
fi
"$TEST_NATIVE_GIT" -C "$repo" fetch --no-tags origin "$branch" --quiet
IFS= read -r version <"$repo/VERSION"
"$TEST_NATIVE_GIT" -C "$repo" fetch --no-tags origin \
	"refs/tags/v${version}:refs/tags/v${version}" --quiet
"$TEST_NATIVE_GIT" -C "$repo" merge --ff-only "origin/$branch" --quiet
EOF
chmod +x "$UPDATE_HELPER_DIR/canonical-recovery-helper.sh"
export CANONICAL_HELPER_CALLS
_AIDEVOPS_UPDATE_HELPER_DIR="$UPDATE_HELPER_DIR"

INSTALL_DIR="$INTEGRATION_REPO"
SETUP_RC=0
SETUP_SHA="$REMOTE_SHA"
printf '%s\n' "$BASE_SHA" >"$HOME/.aidevops/.deployed-sha"
printf '1.0.0\n' >"$HOME/.aidevops/agents/VERSION"
_run_update_setup() {
	local output_mode="$1"
	: "$output_mode"
	printf 'called\n' >>"$SETUP_CALLS"
	printf '%s\n' "$SETUP_SHA" >"$HOME/.aidevops/.deployed-sha"
	return "$SETUP_RC"
}
AGENTS_DIR="$HOME/.aidevops/agents"
AIDEVOPS_SKIP_PULSE_RESTART=1
_AIDEVOPS_UPDATE_TRUE=true
EDITOR_SENTINEL="$TEST_ROOT/editor-sentinel"
cat >"$EDITOR_SENTINEL" <<'EOF'
#!/usr/bin/env bash
printf 'invoked\n' >>"$EDITOR_SENTINEL_RECEIPT"
exit 91
EOF
chmod +x "$EDITOR_SENTINEL"
EDITOR_SENTINEL_RECEIPT="$TEST_ROOT/editor-sentinel-invoked"
export EDITOR_SENTINEL_RECEIPT
export EDITOR="$EDITOR_SENTINEL" VISUAL="$EDITOR_SENTINEL"
export GIT_EDITOR="$EDITOR_SENTINEL" GIT_SEQUENCE_EDITOR="$EDITOR_SENTINEL"

INTEGRATION_LINKED="$TEST_ROOT/integration-linked"
"$TEST_NATIVE_GIT" -C "$INTEGRATION_REPO" worktree add -q -b linked-update-test "$INTEGRATION_LINKED"
INSTALL_DIR="$INTEGRATION_LINKED"
if AIDEVOPS_REAL_GIT_BIN="$TEST_NATIVE_GIT" _update_fetch_main main &&
	[[ "$("$TEST_NATIVE_GIT" -C "$INTEGRATION_LINKED" rev-parse refs/remotes/origin/main)" == "$REMOTE_SHA" ]]; then
	pass "linked checkout fetch bypasses the canonical Git guard shim"
else
	fail "linked checkout fetch bypasses the canonical Git guard shim" "fetch did not use the resolved Git binary"
fi
INSTALL_DIR="$INTEGRATION_REPO"

if integration_output=$(cmd_update --skip-project-sync --compact) &&
	[[ "$("$TEST_NATIVE_GIT" -C "$INTEGRATION_REPO" rev-parse HEAD)" == "$REMOTE_SHA" ]] &&
	grep -q -- '--reason aidevops-update' "$CANONICAL_HELPER_CALLS" &&
	[[ -s "$SETUP_CALLS" ]] &&
	[[ "$integration_output" == *"t18162: task-prefixed update"* ]] &&
	[[ "$integration_output" == *"agents deployed"* ]]; then
	pass "shim-safe audited canonical fast-forward reaches setup and verifies activation"
else
	fail "shim-safe audited canonical fast-forward reaches setup and verifies activation" "$integration_output"
fi
if AIDEVOPS_NON_INTERACTIVE=true cmd_update --skip-project-sync --compact >/dev/null &&
	[[ ! -e "$EDITOR_SENTINEL_RECEIPT" ]] &&
	[[ "$UPDATE_ENVIRONMENT_RECEIPTS" != *"$EDITOR_SENTINEL"* ]] &&
	[[ "$UPDATE_ENVIRONMENT_RECEIPTS" == *"/usr/bin/false|/usr/bin/false|/usr/bin/false|/usr/bin/false|cat|cat|0"* ]]; then
	pass "interactive and non-interactive updates suppress editor and pager inheritance"
else
	fail "interactive and non-interactive updates suppress editor and pager inheritance" \
		"receipt=${UPDATE_ENVIRONMENT_RECEIPTS//$'\n'/;} sentinel=$([[ -e "$EDITOR_SENTINEL_RECEIPT" ]] && printf invoked || printf clean)"
fi

printf 'untracked update fixture\n' >"$INTEGRATION_REPO/untracked-update.txt"
if untracked_output=$(cmd_update --skip-project-sync --compact) &&
	[[ ! -e "$INTEGRATION_REPO/untracked-update.txt" ]] &&
	[[ -f "$HOME/untracked-update-backup/untracked-update.txt" ]] &&
	grep -q -- '^sync-mirror .*--reason aidevops-update' "$CANONICAL_HELPER_CALLS" &&
	[[ "$untracked_output" == *"Preserving untracked canonical files"* ]]; then
	pass "untracked-only canonical update uses lossless mirror synchronization"
else
	fail "untracked-only canonical update uses lossless mirror synchronization" "$untracked_output"
fi

printf 'dirty update fixture\n' >>"$INTEGRATION_REPO/runtime.txt"
helper_calls_before=$(wc -l <"$CANONICAL_HELPER_CALLS")
if dirty_output=$(cmd_update --skip-project-sync --compact 2>&1); then
	fail "dirty canonical checkout remains non-destructive" "unexpected success"
elif [[ "$dirty_output" == *"tracked local changes exist"* ]] &&
	[[ "$(wc -l <"$CANONICAL_HELPER_CALLS")" -eq "$helper_calls_before" ]] &&
	[[ "$("$TEST_NATIVE_GIT" -C "$INTEGRATION_REPO" rev-parse HEAD)" == "$REMOTE_SHA" ]]; then
	pass "dirty canonical checkout remains non-destructive"
else
	fail "dirty canonical checkout remains non-destructive" "$dirty_output"
fi
"$TEST_NATIVE_GIT" -C "$INTEGRATION_REPO" checkout -q -- runtime.txt

rm "$UPDATE_HELPER_DIR/canonical-recovery-helper.sh"
if missing_helper_output=$(_update_fetch_main main 2>&1); then
	fail "missing canonical helper fails with stable-path guidance" "unexpected success"
elif [[ "$missing_helper_output" == *"$HOME/.aidevops/agents/scripts/canonical-recovery-helper.sh"* ]] &&
	[[ "$missing_helper_output" == *"Reinstall aidevops"* ]]; then
	pass "missing canonical helper fails with stable-path guidance"
else
	fail "missing canonical helper fails with stable-path guidance" "$missing_helper_output"
fi

run_activation_stamp_test() (
	# Exercise real activation in an isolated home, including a failure after
	# the link switch and a later source checkout that must not override it.
	export HOME="$TEST_ROOT/activation-home"
	mkdir -p "$HOME/.aidevops/runtime-bundles/old/agents/scripts" "$HOME/.aidevops/runtime-bundles/new/agents/scripts"
	local old_sha="1111111111111111111111111111111111111111"
	local new_sha="2222222222222222222222222222222222222222"
	local bundles="$HOME/.aidevops/runtime-bundles"
	bundles=$(cd "$bundles" && pwd -P) || return 1
	printf 'git_sha=%s\nstatus=validated\n' "$old_sha" >"$bundles/old/agents/.bundle-manifest"
	printf 'git_sha=%s\nstatus=validated\n' "$new_sha" >"$bundles/new/agents/.bundle-manifest"
	cp "$bundles/new/agents/.bundle-manifest" "$bundles/new/manifest"
	ln -s "$bundles/old/agents" "$HOME/.aidevops/agents"
	ln -s "$bundles/retained/agents" "$HOME/.aidevops/previous-runtime-bundle"
	printf '%s\n' "$old_sha" >"$HOME/.aidevops/.deployed-sha"
	# shellcheck source=../setup/modules/agent-deploy.sh
	source "$REPO_ROOT/.agents/scripts/setup/modules/agent-deploy.sh"
	# shellcheck source=../setup/modules/agent-runtime.sh
	source "$REPO_ROOT/.agents/scripts/setup/modules/agent-runtime.sh"
	_runtime_bundle_prune() { return 0; }
	if AIDEVOPS_BUNDLE_FAIL_AT=after-activation _runtime_bundle_activate "$HOME/.aidevops/agents" "$bundles/new"; then return 1; fi
	[[ "$(readlink "$HOME/.aidevops/agents")" == "$bundles/old/agents" ]] || return 1
	[[ "$(<"$HOME/.aidevops/.deployed-sha")" == "$old_sha" ]] || return 1
	[[ "$(readlink "$HOME/.aidevops/previous-runtime-bundle")" == "$bundles/retained/agents" ]] || return 1
	_runtime_bundle_activate "$HOME/.aidevops/agents" "$bundles/new" || return 1
	[[ "$(<"$HOME/.aidevops/.deployed-sha")" == "$new_sha" ]] || return 1
	_write_deployed_agents_sha "$REPO_ROOT" || return 1
	[[ "$(<"$HOME/.aidevops/.deployed-sha")" == "$new_sha" ]] || return 1
	# Actual malformed manifest failure restores the link and retains the stamp.
	printf 'git_sha=invalid\n' >"$bundles/old/agents/.bundle-manifest"
	if _runtime_bundle_activate "$HOME/.aidevops/agents" "$bundles/old"; then return 1; fi
	[[ "$(readlink "$HOME/.aidevops/agents")" == "$bundles/new/agents" ]] || return 1
	[[ "$(<"$HOME/.aidevops/.deployed-sha")" == "$new_sha" ]] || return 1
	[[ "$(readlink "$HOME/.aidevops/previous-runtime-bundle")" == "$bundles/old/agents" ]] || return 1
	printf 'git_sha=%s\nstatus=validated\n' "$old_sha" >"$bundles/old/agents/.bundle-manifest"
	_runtime_bundle_activate "$HOME/.aidevops/agents" "$bundles/old" || return 1
	# A postcondition failure restores both the previous tree and its stamp.
	_verify_deployed_agents_tree() { return 1; }
	if _verify_agents_deploy_or_restore "$REPO_ROOT/.agents" "$HOME/.aidevops/agents"; then return 1; fi
	[[ "$(readlink "$HOME/.aidevops/agents")" == "$bundles/new/agents" ]] || return 1
	[[ "$(<"$HOME/.aidevops/.deployed-sha")" == "$new_sha" ]] || return 1
	# A concurrent activation must not be undone by this invocation's verifier.
	_runtime_bundle_activate "$HOME/.aidevops/agents" "$bundles/old" || return 1
	_runtime_bundle_switch_link "$HOME/.aidevops/agents" "$bundles/new/agents" || return 1
	_runtime_bundle_write_active_sha "$HOME/.aidevops/agents" || return 1
	if _verify_agents_deploy_or_restore "$REPO_ROOT/.agents" "$HOME/.aidevops/agents"; then return 1; fi
	[[ "$(readlink "$HOME/.aidevops/agents")" == "$bundles/new/agents" ]] || return 1
	[[ "$(<"$HOME/.aidevops/.deployed-sha")" == "$new_sha" ]] || return 1
	# Exercise setup's actual convergence failure path, not just tree checks.
	INSTALL_DIR="$REPO_ROOT"
	extract_function _setup_ai_session_verify_deploy "$TEST_ROOT/setup-verify.sh" \
		"$REPO_ROOT/.agents/scripts/setup/modules/setup-execution.sh"
	# shellcheck source=/dev/null
	source "$TEST_ROOT/setup-verify.sh"
	_runtime_bundle_activate "$HOME/.aidevops/agents" "$bundles/old" || return 1
	VERIFY_RC=0
	_setup_ai_session_verify_deploy "$old_sha" || return 1
	[[ "$(<"$HOME/.aidevops/.deployed-sha")" == "$old_sha" ]] || return 1
	VERIFY_RC=1
	VERIFY_ERROR="injected convergence failure"
	if _setup_ai_session_verify_deploy "$old_sha"; then return 1; fi
	[[ "$(readlink "$HOME/.aidevops/agents")" == "$bundles/new/agents" ]] || return 1
	[[ "$(<"$HOME/.aidevops/.deployed-sha")" == "$new_sha" ]] || return 1
	# Capture candidate ownership, then perform a real concurrent activation.
	_runtime_bundle_activate "$HOME/.aidevops/agents" "$bundles/old" || return 1
	local candidate_root="$_AIDEVOPS_ACTIVE_BUNDLE_ROOT"
	local previous_root="$_AIDEVOPS_PREVIOUS_BUNDLE_ROOT"
	_runtime_bundle_activate "$HOME/.aidevops/agents" "$bundles/new" || return 1
	_AIDEVOPS_ACTIVE_BUNDLE_ROOT="$candidate_root"
	_AIDEVOPS_PREVIOUS_BUNDLE_ROOT="$previous_root"
	if _setup_ai_session_verify_deploy "$old_sha"; then return 1; fi
	[[ "$(readlink "$HOME/.aidevops/agents")" == "$bundles/new/agents" ]] || return 1
	[[ "$(<"$HOME/.aidevops/.deployed-sha")" == "$new_sha" ]] || return 1
	# Model CLI setup as a subprocess: rollback must use its receipt rather
	# than the parent's stale activation globals or an observed current link.
	INSTALL_DIR="$REPO_ROOT"
	_AIDEVOPS_REAL_HOME="$HOME"
	local concurrent=false
	_run_update_setup() (
		_runtime_bundle_activate "$HOME/.aidevops/agents" "$bundles/old" || return 1
		if [[ "$concurrent" == true ]]; then
			unset AIDEVOPS_UPDATE_ROLLBACK_RECEIPT
			_runtime_bundle_activate "$HOME/.aidevops/agents" "$bundles/new" || return 1
		fi
		return 0
	)
	if _run_update_setup_transaction compact "$old_sha"; then return 1; fi
	[[ "$(readlink "$HOME/.aidevops/agents")" == "$bundles/new/agents" ]] || return 1
	[[ "$(<"$HOME/.aidevops/.deployed-sha")" == "$new_sha" ]] || return 1
	concurrent=true
	if _run_update_setup_transaction compact "$old_sha"; then return 1; fi
	[[ "$(readlink "$HOME/.aidevops/agents")" == "$bundles/new/agents" ]] || return 1
	[[ "$(<"$HOME/.aidevops/.deployed-sha")" == "$new_sha" ]] || return 1
	# An unwritable receipt must fail activation without leaving the candidate.
	if AIDEVOPS_UPDATE_ROLLBACK_RECEIPT="$bundles" _runtime_bundle_activate "$HOME/.aidevops/agents" "$bundles/old"; then return 1; fi
	[[ "$(readlink "$HOME/.aidevops/agents")" == "$bundles/new/agents" ]] || return 1
	[[ "$(<"$HOME/.aidevops/.deployed-sha")" == "$new_sha" ]] || return 1
	# First-install convergence failure has no previous link or stamp to keep.
	rm "$HOME/.aidevops/agents" "$HOME/.aidevops/.deployed-sha"
	_runtime_bundle_activate "$HOME/.aidevops/agents" "$bundles/old" || return 1
	if _setup_ai_session_verify_deploy "$old_sha"; then return 1; fi
	[[ ! -e "$HOME/.aidevops/agents" && ! -L "$HOME/.aidevops/agents" ]] || return 1
	[[ ! -e "$HOME/.aidevops/.deployed-sha" ]] || return 1
	return 0
)

if run_activation_stamp_test; then
	pass "locked activation stamps its manifest and preserves rollback convergence"
else
	fail "locked activation stamps its manifest and preserves rollback convergence" "activation or stamp mismatch"
fi

# GH#42567: interactive exit-78 broker mismatch reconciles signed broker and
# retries deployment once; unreleased-main (rc 2) and non-interactive (rc 1)
# fail closed without retrying setup.
run_source_access_exit78_test() (
	local calls_file="$TEST_ROOT/exit78-setup.calls"
	local reconcile_file="$TEST_ROOT/exit78-reconcile.calls"
	local out="" rc=0
	_AIDEVOPS_REAL_HOME="$TEST_ROOT/exit78-home"
	mkdir -p "$_AIDEVOPS_REAL_HOME/.aidevops/agents"
	printf '3.39.999\n' >"$_AIDEVOPS_REAL_HOME/.aidevops/agents/VERSION"
	_update_verify_deployment_state() { return 0; }
	_run_update_setup() {
		local n=0
		[[ -f "$calls_file" ]] && n=$(<"$calls_file")
		n=$((n + 1))
		printf '%s' "$n" >"$calls_file"
		if [[ "$n" -eq 1 ]]; then
			return 78
		fi
		return 0
	}
	_run_update_source_access_reconciliation() {
		printf '%s\n' "${1:-finish}" >>"$reconcile_file"
		return 0
	}
	out=$(_run_update_setup_transaction compact "deadbeef" 2>&1) || rc=$?
	[[ "$rc" -eq 0 && "$(<"$calls_file")" == "2" && "$(<"$reconcile_file")" == "predeploy" &&
		"$out" == *"Retrying deployment after signed source-access broker reconciliation"* ]] || return 1

	# Unreleased main (reconcile returns 2): no retry, deferred warning.
	rm -f "$calls_file" "$reconcile_file"
	_run_update_source_access_reconciliation() {
		printf '%s\n' "${1:-finish}" >>"$reconcile_file"
		return 2
	}
	rc=0
	out=$(_run_update_setup_transaction compact "deadbeef" 2>&1) || rc=$?
	[[ "$rc" -eq 1 && "$(<"$calls_file")" == "1" && "$out" == *"Agent deployment deferred (exit 78)"* ]] || return 1

	# Blocked/non-interactive (reconcile returns 1): no retry, refused error.
	rm -f "$calls_file" "$reconcile_file"
	_run_update_source_access_reconciliation() {
		printf '%s\n' "${1:-finish}" >>"$reconcile_file"
		return 1
	}
	rc=0
	out=$(_run_update_setup_transaction compact "deadbeef" 2>&1) || rc=$?
	[[ "$rc" -eq 1 && "$(<"$calls_file")" == "1" && "$out" == *"Agent deployment refused (exit 78)"* ]] || return 1
	return 0
)

if run_source_access_exit78_test; then
	pass "exit-78 broker mismatch reconciles signed release before retrying and defers unreleased main (GH#42567)"
else
	fail "exit-78 broker mismatch reconciles signed release before retrying and defers unreleased main (GH#42567)" "transaction exit-78 behavior mismatch"
fi

printf '%s passed, %s failed\n' "$PASS_COUNT" "$FAIL_COUNT"
[[ "$FAIL_COUNT" -eq 0 ]]
