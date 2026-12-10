#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
# GH#42042: automated sessions with a PTY must not block on a sudo prompt.
set -u

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
PASS=0
FAIL=0

check() {
	local name="$1"
	local rc="$2"
	if [[ "$rc" -eq 0 ]]; then
		PASS=$((PASS + 1))
		echo "PASS: $name"
	else
		FAIL=$((FAIL + 1))
		echo "FAIL: $name"
	fi
	return 0
}

# Extract the two functions under test from aidevops.sh
sed -n '/^_update_source_access_automated_session() {/,/^}/p;/^_run_update_source_access_reconciliation() {/,/^}/p' \
	"$REPO_ROOT/aidevops.sh" >"$TMP/funcs.sh"

mkdir -p "$TMP/home/.aidevops/agents/scripts"
: >"$TMP/home/.aidevops/agents/scripts/source_access_core.py"
: >"$TMP/home/.aidevops/agents/scripts/source-access-helper.py"

cat >"$TMP/driver.sh" <<'EOF'
_AIDEVOPS_REAL_HOME="$1"
INSTALL_DIR="$2/nonexistent-install"
print_info() { return 0; }
print_success() { return 0; }
print_warning() { echo "WARN: $*"; return 0; }
sudo() { echo "SUDO_CALLED"; return 1; }
# shellcheck disable=SC1090
source "$3"
_run_update_source_access_reconciliation
echo "RC=$?"
EOF

run_case() {
	local env_assign="$1"
	local -a clean_env=(
		env
		-u AIDEVOPS_NON_INTERACTIVE
		-u AIDEVOPS_SOURCE_ACCESS_INTERACTIVE
		-u CI
		-u AIDEVOPS_HEADLESS
		-u OPENCODE
		-u CLAUDECODE
		-u CODEX_SANDBOX
		-u ANTIGRAVITY_AGENT
		-u CURSOR_AGENT
		-u GEMINI_CLI
	)
	if [[ -n "$env_assign" ]]; then
		clean_env+=("$env_assign")
	fi
	if command -v script >/dev/null 2>&1; then
		if [[ "$(uname -s)" == "Darwin" ]]; then
			"${clean_env[@]}" script -q /dev/null bash "$TMP/driver.sh" "$TMP/home" "$TMP" "$TMP/funcs.sh"
		else
			"${clean_env[@]}" script -qec "bash $TMP/driver.sh $TMP/home $TMP $TMP/funcs.sh" /dev/null
		fi
	else
		"${clean_env[@]}" bash "$TMP/driver.sh" "$TMP/home" "$TMP" "$TMP/funcs.sh"
	fi
	return 0
}

for marker in AIDEVOPS_NON_INTERACTIVE=true AIDEVOPS_SOURCE_ACCESS_INTERACTIVE=false CI=true AIDEVOPS_HEADLESS=1 ANTIGRAVITY_AGENT=1; do
	out="$(run_case "$marker" 2>&1)"
	rc=0
	[[ "$out" == *"RC=0"* && "$out" == *"WARN:"* && "$out" != *"Password"* ]] || rc=1
	check "defers without prompting ($marker)" "$rc"
done

# Negative case: plain human session (no automation markers) is not treated as automated.
neg_rc=0
if env -u AIDEVOPS_NON_INTERACTIVE -u AIDEVOPS_SOURCE_ACCESS_INTERACTIVE -u CI -u AIDEVOPS_HEADLESS \
	-u OPENCODE -u CLAUDECODE -u CODEX_SANDBOX -u ANTIGRAVITY_AGENT -u CURSOR_AGENT -u GEMINI_CLI \
	bash -c 'source "$1"; _update_source_access_automated_session' _ "$TMP/funcs.sh"; then
	neg_rc=1
fi
check "plain human session is not classified as automated" "$neg_rc"

# GH#42567: predeploy mode returns 1 in automated sessions (never prompts) and
# returns 2 without prompting when local main has unreleased broker commits
# beyond the local v<VERSION> tag.
cat >"$TMP/predeploy-driver.sh" <<'EOF'
_AIDEVOPS_REAL_HOME="$1"
INSTALL_DIR="$2"
print_info() { echo "INFO: $*"; return 0; }
print_success() { echo "OK: $*"; return 0; }
print_warning() { echo "WARN: $*"; return 0; }
sudo() { echo "SUDO_CALLED"; return 1; }
# shellcheck disable=SC1090
source "$3"
_run_update_source_access_reconciliation predeploy
echo "RC=$?"
EOF

auto_predeploy_out=$(env -u AIDEVOPS_NON_INTERACTIVE -u AIDEVOPS_SOURCE_ACCESS_INTERACTIVE -u CI -u AIDEVOPS_HEADLESS \
	-u OPENCODE -u CLAUDECODE -u CODEX_SANDBOX -u ANTIGRAVITY_AGENT -u CURSOR_AGENT -u GEMINI_CLI \
	ANTIGRAVITY_AGENT=1 bash "$TMP/predeploy-driver.sh" "$TMP/home" "$TMP/nonexistent-install" "$TMP/funcs.sh" 2>&1)
auto_predeploy_rc=0
[[ "$auto_predeploy_out" == *"RC=1"* && "$auto_predeploy_out" != *"SUDO_CALLED"* ]] || auto_predeploy_rc=1
check "predeploy mode fails closed (rc 1) without prompting in automated/non-TTY session" "$auto_predeploy_rc"

# Unreleased broker change beyond v1.0.0 tag returns 2 without running setup.sh even on a human PTY.
unreleased_repo="$TMP/unreleased-repo"
mkdir -p "$unreleased_repo/.agents/scripts"
git -C "$unreleased_repo" init -q
git -C "$unreleased_repo" config user.email "test@example.com"
git -C "$unreleased_repo" config user.name "Test User"
printf '1.0.0\n' >"$unreleased_repo/VERSION"
printf '# v1 helper\n' >"$unreleased_repo/.agents/scripts/source-access-helper.py"
printf '# v1 core\n' >"$unreleased_repo/.agents/scripts/source_access_core.py"
printf '# v1 docs\n' >"$unreleased_repo/.agents/scripts/source_access_documents.py"
printf '#!/usr/bin/env bash\necho SETUP_SHOULD_NOT_RUN\nexit 99\n' >"$unreleased_repo/setup.sh"
git -C "$unreleased_repo" add -A
git -C "$unreleased_repo" commit -q --no-gpg-sign -m "release v1.0.0"
git -c tag.gpgSign=false -c tag.forceSignAnnotated=false -C "$unreleased_repo" tag v1.0.0
printf '# unreleased docs change\n' >"$unreleased_repo/.agents/scripts/source_access_documents.py"
git -C "$unreleased_repo" add .agents/scripts/source_access_documents.py
git -C "$unreleased_repo" commit -q --no-gpg-sign -m "unreleased broker docs change"

if command -v script >/dev/null 2>&1 && [[ "$(uname -s)" == "Darwin" ]]; then
	unreleased_out=$(env -u AIDEVOPS_NON_INTERACTIVE -u AIDEVOPS_SOURCE_ACCESS_INTERACTIVE -u CI -u AIDEVOPS_HEADLESS \
		-u OPENCODE -u CLAUDECODE -u CODEX_SANDBOX -u ANTIGRAVITY_AGENT -u CURSOR_AGENT -u GEMINI_CLI \
		script -q /dev/null bash "$TMP/predeploy-driver.sh" "$TMP/home" "$unreleased_repo" "$TMP/funcs.sh" 2>&1)
else
	unreleased_out=$(env -u AIDEVOPS_NON_INTERACTIVE -u AIDEVOPS_SOURCE_ACCESS_INTERACTIVE -u CI -u AIDEVOPS_HEADLESS \
		-u OPENCODE -u CLAUDECODE -u CODEX_SANDBOX -u ANTIGRAVITY_AGENT -u CURSOR_AGENT -u GEMINI_CLI \
		bash "$TMP/predeploy-driver.sh" "$TMP/home" "$unreleased_repo" "$TMP/funcs.sh" 2>&1)
fi
unreleased_rc=0
[[ "$unreleased_out" == *"RC=2"* && "$unreleased_out" == *"unreleased broker changes beyond v1.0.0"* &&
	"$unreleased_out" != *"SETUP_SHOULD_NOT_RUN"* ]] || unreleased_rc=1
check "predeploy mode returns 2 and skips setup when main has unreleased broker changes beyond tag" "$unreleased_rc"

# Released tag matching HEAD in an interactive human PTY runs setup --stage source-access and returns 0.
released_repo="$TMP/released-repo"
mkdir -p "$released_repo/.agents/scripts"
git -C "$released_repo" init -q
git -C "$released_repo" config user.email "test@example.com"
git -C "$released_repo" config user.name "Test User"
printf '2.0.0\n' >"$released_repo/VERSION"
printf '# v2 helper\n' >"$released_repo/.agents/scripts/source-access-helper.py"
printf '# v2 core\n' >"$released_repo/.agents/scripts/source_access_core.py"
printf '# v2 docs\n' >"$released_repo/.agents/scripts/source_access_documents.py"
cat >"$released_repo/setup.sh" <<'EOF'
#!/usr/bin/env bash
echo "SETUP_CALLED interactive=${AIDEVOPS_SOURCE_ACCESS_INTERACTIVE:-} args=$*"
exit 0
EOF
git -C "$released_repo" add -A
git -C "$released_repo" commit -q --no-gpg-sign -m "release v2.0.0"
git -c tag.gpgSign=false -c tag.forceSignAnnotated=false -C "$released_repo" tag v2.0.0
if command -v script >/dev/null 2>&1; then
	if [[ "$(uname -s)" == "Darwin" ]]; then
		released_out=$(env -u AIDEVOPS_NON_INTERACTIVE -u AIDEVOPS_SOURCE_ACCESS_INTERACTIVE -u CI -u AIDEVOPS_HEADLESS \
			-u OPENCODE -u CLAUDECODE -u CODEX_SANDBOX -u ANTIGRAVITY_AGENT -u CURSOR_AGENT -u GEMINI_CLI \
			script -q /dev/null bash "$TMP/predeploy-driver.sh" "$TMP/home" "$released_repo" "$TMP/funcs.sh" 2>&1)
	else
		released_out=$(env -u AIDEVOPS_NON_INTERACTIVE -u AIDEVOPS_SOURCE_ACCESS_INTERACTIVE -u CI -u AIDEVOPS_HEADLESS \
			-u OPENCODE -u CLAUDECODE -u CODEX_SANDBOX -u ANTIGRAVITY_AGENT -u CURSOR_AGENT -u GEMINI_CLI \
			script -qec "bash $TMP/predeploy-driver.sh $TMP/home $released_repo $TMP/funcs.sh" /dev/null 2>&1)
	fi
	released_rc=0
	[[ "$released_out" == *"RC=0"* && "$released_out" == *"SETUP_CALLED interactive=true args=--stage source-access"* ]] || released_rc=1
	check "predeploy mode runs signed source-access setup in interactive human PTY when HEAD matches tag" "$released_rc"
fi

echo "Passed: $PASS Failed: $FAIL"
[[ "$FAIL" -eq 0 ]]
