#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)" || exit 1
GUARD="${SCRIPT_DIR}/canonical-git-command-guard.py"
SHIM="${SCRIPT_DIR}/git"
# Darwin's template-free mktemp can ignore TMPDIR. Use the same temp-root
# selection as canonical_git_scratch.py, not an extra guard exemption.
TEST_ROOT=$(python3 -c 'import tempfile; print(tempfile.mkdtemp())') || exit 1
trap 'rm -rf "$TEST_ROOT" "$NON_TEMP_ROOT"' EXIT
REPO="${TEST_ROOT}/repo"
LINKED="${TEST_ROOT}/linked"
PASSWORD_REPO="${TEST_ROOT}/password-store"
MARKED_REPO="${TEST_ROOT}/marked-repo"
NON_TEMP_ROOT=$(mktemp -d "${HOME}/canonical-git-guard.XXXXXX")
NON_TEMP_MARKED_REPO="${NON_TEMP_ROOT}/marked-repo"
SEPARATE_REPO="${TEST_ROOT}/separate-repo"
SEPARATE_GIT_DIR="${TEST_ROOT}/separate-repo-git"
SNAPSHOT_REPO="${TEST_ROOT}/snapshot.git"
TESTS=0
FAILURES=0

# Hermetic Git config: runners (for example headless workers with signing
# setup) export GIT_CONFIG_COUNT/KEY_n/VALUE_n, which the guard treats as an
# inherited config override and which outranks fixture repo config.
while IFS= read -r _git_config_var; do
	unset "$_git_config_var"
done < <(compgen -v | grep -E '^GIT_CONFIG_(COUNT|KEY_[0-9]+|VALUE_[0-9]+|PARAMETERS)$' || true)
unset _git_config_var

# Native Git and a minimal system PATH from the caller's PATH, so the fixture
# also runs where git/bash/python3 are not in /usr/bin (no FHS layout).
# The resolver skips aidevops Git shims that may lead the caller's PATH.
# shellcheck disable=SC2016 # Expanded by the child shell.
NATIVE_GIT=$(bash -c 'source "$1/runtime-env.sh" && aidevops_resolve_native_git' _ "$SCRIPT_DIR") || exit 1
NATIVE_BASH=$(type -P bash) || exit 1
# Keep the selected native Git ahead of env/bash directories, which can also
# contain a different Git (Apple Git versus Homebrew Git on macOS).
TEST_SYS_PATH="${NATIVE_GIT%/*}"
for _tool in env bash git python3; do
	_tool_path=$(type -P "$_tool") || exit 1
	[[ "$_tool" == git ]] && _tool_path="$NATIVE_GIT"
	_tool_dir="${_tool_path%/*}"
	case ":${TEST_SYS_PATH}:" in
	*":${_tool_dir}:"*) ;;
	*) TEST_SYS_PATH="${TEST_SYS_PATH:+${TEST_SYS_PATH}:}${_tool_dir}" ;;
	esac
done
TEST_SYS_PATH="${TEST_SYS_PATH}:/usr/bin:/bin"
unset _tool _tool_path _tool_dir

# Fixture setup must bypass the guard under test; policy assertions invoke the
# shim explicitly below.
git() {
	"$NATIVE_GIT" "$@"
	return $?
}

pass() {
	TESTS=$((TESTS + 1))
	printf 'PASS %s\n' "$1"
	return 0
}
fail() {
	TESTS=$((TESTS + 1))
	FAILURES=$((FAILURES + 1))
	printf 'FAIL %s\n' "$1"
	return 0
}

mkdir -p "$REPO"
git -C "$REPO" init -q -b main
git -C "$REPO" config user.name Test
git -C "$REPO" config user.email test@example.invalid
git -C "$REPO" config commit.gpgsign false
printf 'seed\n' >"${REPO}/README.md"
git -C "$REPO" add README.md
git -C "$REPO" commit -q -m seed
INITIAL_HEAD=$(git -C "$REPO" rev-parse HEAD)
REPOS_FILE="${TEST_ROOT}/repos.json"
printf '{"initialized_repos":[{"path":"%s"},{"path":"%s"},{"path":"%s"}]}\n' \
	"$REPO" "$SEPARATE_REPO" "$MARKED_REPO" >"$REPOS_FILE"
export AIDEVOPS_REPOS_FILE="$REPOS_FILE"

mkdir -p "$PASSWORD_REPO"
git -C "$PASSWORD_REPO" init -q -b main
printf 'encrypted fixture\n' >"${PASSWORD_REPO}/test-secret.gpg"

mkdir -p "$MARKED_REPO"
git -C "$MARKED_REPO" init -q -b main
printf '{}\n' >"${MARKED_REPO}/.aidevops.json"
printf 'managed fixture\n' >"${MARKED_REPO}/managed.txt"
mkdir -p "$NON_TEMP_MARKED_REPO"
git -C "$NON_TEMP_MARKED_REPO" init -q -b main
printf '{}\n' >"${NON_TEMP_MARKED_REPO}/.aidevops.json"
printf 'managed fixture\n' >"${NON_TEMP_MARKED_REPO}/managed.txt"
UNREGISTERED_REPO="${TEST_ROOT}/unregistered-repo"
mkdir -p "$UNREGISTERED_REPO"
git -C "$UNREGISTERED_REPO" init -q -b main
printf '{}\n' >"${UNREGISTERED_REPO}/.aidevops.json"
printf 'disposable fixture\n' >"${UNREGISTERED_REPO}/disposable.txt"

mkdir -p "$SEPARATE_REPO"
git init -q -b main --separate-git-dir "$SEPARATE_GIT_DIR" "$SEPARATE_REPO"
printf '{}\n' >"${SEPARATE_REPO}/.aidevops.json"

assert_blocked() {
	local name="$1"
	local command="$2"
	local cwd="${3:-$REPO}"
	local output=""
	output=$(python3 "$GUARD" --cwd "$cwd" --command "$command" 2>&1)
	local rc=$?
	if [[ "$rc" -eq 42 && "$output" == *"BLOCKED by canonical Git guard"* ]]; then
		pass "$name"
	else
		fail "$name (rc=$rc output=$output)"
	fi
	return 0
}

assert_allowed() {
	local name="$1"
	local cwd="$2"
	local command="$3"
	if python3 "$GUARD" --cwd "$cwd" --command "$command" >/dev/null 2>&1; then
		pass "$name"
	else
		fail "$name"
	fi
	return 0
}

assert_allowed_with_temp_root() {
	local name="$1"
	local cwd="$2"
	local command="$3"
	if TMPDIR="$TEST_ROOT" python3 "$GUARD" --cwd "$cwd" --command "$command" >/dev/null 2>&1; then
		pass "$name"
	else
		fail "$name"
	fi
	return 0
}

# GH#34676: clone writes to its explicit destination, not the canonical cwd.
mkdir -p "$TEST_ROOT/empty-clone" "$TEST_ROOT/nonempty-clone"
printf 'existing\n' >"$TEST_ROOT/nonempty-clone/file"
ln -s "$REPO" "$TEST_ROOT/canonical-alias"
assert_allowed "allows clone outside canonical cwd" "$REPO" "git clone '$REPO' '$TEST_ROOT/new-clone'"
assert_allowed "allows clone into an empty directory" "$REPO" "git clone '$REPO' '$TEST_ROOT/empty-clone'"
assert_allowed "allows relative outside clone destination" "$REPO" "git clone '$REPO' ../new-clone"
assert_allowed "resolves chained -C for clone" "$TEST_ROOT" "git -C repo -C . clone --depth 1 '$REPO' ../new-clone"
assert_allowed "parses clone branch and option terminator" "$REPO" "git clone -b main -- '$REPO' '$TEST_ROOT/new-clone'"
assert_allowed "allows outside auxiliary clone paths" "$REPO" "git clone --separate-git-dir='$TEST_ROOT/new.git' --template '$TEST_ROOT/template' '$REPO' '$TEST_ROOT/new-clone'"
assert_allowed "allows gh credential reset prefix" "$REPO" "git -c credential.https://github.com.helper= clone '$REPO' '$TEST_ROOT/new-clone'"
assert_blocked "blocks arbitrary credential helper prefix" "git -c credential.helper='!sh -c unsafe' clone '$REPO' '$TEST_ROOT/new-clone'"
assert_blocked "blocks credential helper shell suffix" "git -c credential.helper='!gh auth git-credential; true' clone '$REPO' '$TEST_ROOT/new-clone'"
assert_blocked "blocks untrusted gh credential executable" "git -c credential.helper='!$TEST_ROOT/gh auth git-credential' clone '$REPO' '$TEST_ROOT/new-clone'"
if python3 - "$SCRIPT_DIR" <<'PY'; then
import sys
sys.path.insert(0, sys.argv[1])
from canonical_git_clone import _gh_credential_executable

assert _gh_credential_executable('!"/usr/bin/gh" auth git-credential') == '/usr/bin/gh'
for helper in (
    '!"/usr/bin/gh"\nauth git-credential',
    '!"/usr/bin/gh" auth git-credential; true',
    '!"/usr/bin/$(command)/gh" auth git-credential',
    '!gh auth git-credential',
):
    assert not _gh_credential_executable(helper), helper
PY
	pass "gh credential grammar rejects shell control syntax before trust checks"
else
	fail "gh credential grammar rejects shell control syntax before trust checks"
fi
assert_blocked "blocks clone without explicit destination" "git clone '$REPO'"
assert_blocked "blocks clone within canonical checkout" "git clone '$REPO' nested"
assert_blocked "blocks clone within another canonical checkout" "git clone '$REPO' '$MARKED_REPO/nested'"
assert_blocked "blocks clone into a nonempty directory" "git clone '$REPO' '$TEST_ROOT/nonempty-clone'"
assert_blocked "blocks clone via symlink into canonical checkout" "git clone '$REPO' '$TEST_ROOT/canonical-alias/nested'"
assert_blocked "blocks clone with canonical separate git dir" "git clone --separate-git-dir '$REPO/.git/objects/new' '$REPO' '$TEST_ROOT/new-clone'"
assert_blocked "blocks clone with canonical template" "git clone --template='$REPO/.git' '$REPO' '$TEST_ROOT/new-clone'"
assert_blocked "blocks clone into registered separate metadata" "git clone --separate-git-dir '$SEPARATE_GIT_DIR/clone' '$REPO' '$TEST_ROOT/new-clone'"
assert_blocked "blocks clone into nonempty auxiliary directory" "git clone --separate-git-dir '$TEST_ROOT/nonempty-clone' '$REPO' '$TEST_ROOT/new-clone'"
assert_blocked "blocks clone object-directory redirection" "env GIT_OBJECT_DIRECTORY='$REPO/.git/objects' git clone --no-local '$REPO' '$TEST_ROOT/new-clone'"
assert_blocked "blocks clone global config override" "env GIT_CONFIG_GLOBAL='$TEST_ROOT/config' git clone '$REPO' '$TEST_ROOT/new-clone'"
assert_blocked "blocks clone system config override" "env GIT_CONFIG_SYSTEM='$TEST_ROOT/config' git clone '$REPO' '$TEST_ROOT/new-clone'"
GIT_OBJECT_DIRECTORY="$REPO/.git/objects" assert_blocked "blocks inherited clone object override" "git clone '$REPO' '$TEST_ROOT/new-clone'"
GIT_CONFIG_GLOBAL="$TEST_ROOT/config" assert_blocked "blocks inherited clone config override" "git clone '$REPO' '$TEST_ROOT/new-clone'"
assert_blocked "blocks clone config redirection" "git clone -c core.worktree='$REPO' '$REPO' '$TEST_ROOT/new-clone'"
assert_blocked "blocks unknown clone options" "git clone --unknown '$REPO' '$TEST_ROOT/new-clone'"
# shellcheck disable=SC2016
assert_blocked "blocks unresolved clone destination" 'git clone source "$DESTINATION"'
if (cd "$REPO" && PATH="${SCRIPT_DIR}:${TEST_SYS_PATH}" "$SHIM" clone -q "$REPO" "$TEST_ROOT/runtime-clone") &&
	[[ "$(git -C "$TEST_ROOT/runtime-clone" rev-parse HEAD)" == "$INITIAL_HEAD" ]]; then
	pass "PATH shim performs a real outside clone from canonical cwd"
else
	fail "PATH shim performs a real outside clone from canonical cwd"
fi

# GH#34179: version flags have no subcommand, but are exact read-only queries.
assert_allowed "allows canonical version flag" "$REPO" "git --version"
assert_allowed "allows canonical short version flag" "$REPO" "git -v"
assert_allowed "allows version flag with canonical -C target" "$REPO" "git -C '$REPO' --version"
assert_blocked "blocks unknown flag-only invocation" "git --unknown"
assert_blocked "blocks unknown flag before version" "git --unknown --version"
assert_blocked "blocks unknown flag after version" "git --version --unknown"
assert_blocked "blocks malformed -C version invocation" "git -C --version"
assert_blocked "blocks version followed by canonical mutation" "git --version branch -M renamed"
assert_blocked "blocks version after canonical mutation" "git branch -M renamed --version"
assert_blocked "blocks option terminator before version" "git -- --version"
# shellcheck disable=SC2016
assert_blocked "blocks unresolved version -C target" 'git -C "$REPO" --version'
assert_blocked "blocks chained mutation after version" "git --version && git branch -M renamed"
assert_blocked "blocks canonical detached switch" "git switch --detach main"
GUIDANCE_OUTPUT=$(python3 "$GUARD" --cwd "$REPO" --command "git pull --ff-only origin main" 2>&1)
RECOVERY_HELPER="${SCRIPT_DIR}/canonical-recovery-helper.sh"
QUOTED_RECOVERY_HELPER=$(python3 -c 'import shlex, sys; print(shlex.quote(sys.argv[1]))' "$RECOVERY_HELPER")
if [[ "$GUIDANCE_OUTPUT" == *"${QUOTED_RECOVERY_HELPER} fast-forward-current"* && -x "$RECOVERY_HELPER" ]]; then
	pass "blocked canonical pull points to an executable audited fast-forward workflow"
else
	fail "blocked canonical pull omits executable audited fast-forward guidance"
fi
assert_blocked "blocks canonical branch rename" "git branch -m main safety/example"
assert_blocked "blocks canonical branch creation with reflog flag" "git branch -l feature/new"
assert_blocked "blocks canonical non-default switch" "git switch safety/example"
assert_blocked "blocks git -C canonical reset" "git -C '$REPO' reset --hard HEAD"
assert_blocked "blocks relative git -C canonical reset" "cd '$TEST_ROOT' && git -C repo reset --hard HEAD"
# shellcheck disable=SC2016
assert_blocked "blocks variable-derived git -C target" '/usr/bin/git -C "$REPO" switch --detach main'
# shellcheck disable=SC2016
assert_blocked "blocks command-substitution git -C target" '/usr/bin/git -C "$(pwd)" branch -M renamed'
# shellcheck disable=SC2016
assert_blocked "blocks attached variable git-dir target" '/usr/bin/git --git-dir="$REPO/.git" --work-tree="$REPO" switch --detach main'
# shellcheck disable=SC2016
assert_blocked "blocks environment variable Git target" 'env GIT_DIR="$REPO/.git" GIT_WORK_TREE="$REPO" /usr/bin/git switch --detach main'
assert_blocked "blocks literal environment Git target" "env GIT_DIR='$REPO/.git' GIT_WORK_TREE='$REPO' /usr/bin/git switch --detach main"
# shellcheck disable=SC2016
assert_blocked "blocks quoted environment assignment name" 'env '\''GIT_DIR='\''"$REPO/.git" '\''GIT_WORK_TREE='\''"$REPO" /usr/bin/git switch --detach main'
assert_blocked "blocks tilde git -C target" '/usr/bin/git -C ~/repo switch --detach main'
assert_blocked "blocks wrapped canonical switch" "env TEST=1 command git switch feature/example"
assert_blocked "blocks nested absolute Git bypass" "bash -c '/usr/bin/git switch --detach main'"
assert_blocked "blocks chained canonical mutation" "git status && git branch -M renamed"
# GH#41764: an unquoted newline separates commands; before, the second line
# became arguments of the first Git invocation and escaped classification.
assert_blocked "blocks a canonical mutation on the line after a read-only Git call" "git status"$'\n'"git branch -M renamed"
assert_blocked "blocks canonical mutation after an operator and newline" "git status &&"$'\n'"git branch -M renamed"
assert_blocked "blocks canonical mutation after a newline-separated cd" "cd '$REPO'"$'\n'"git branch -M renamed" "$TEST_ROOT"
assert_allowed "a quoted newline stays inside its Git argument" "$REPO" "git log -1 --format='a"$'\n'"b'"
# A backslash continuation or a newline-only quoted word must not truncate the
# invocation and hide the mutation arguments after it.
assert_blocked "blocks canonical mutation behind a backslash continuation" "/usr/bin/git branch \\"$'\n'" -D feature/example"
assert_blocked "blocks canonical mutation behind a newline-only quoted word" "git branch --format '"$'\n'"' -D feature/example"
assert_blocked "blocks canonical update-ref plumbing" "/usr/bin/git update-ref refs/heads/main HEAD"
assert_blocked "blocks canonical bundle creation" "git bundle create '$TEST_ROOT/commits.bundle' HEAD"
assert_blocked "blocks canonical bundle unbundle" "git bundle unbundle '$TEST_ROOT/commits.bundle'"
assert_blocked "blocks canonical hash-object writes" "git hash-object -w --stdin"
assert_blocked "blocks combined canonical hash-object write flags" "git hash-object -wt blob --stdin"
assert_blocked "blocks merge-tree writes in a canonical checkout" \
	"git merge-tree --write-tree '$INITIAL_HEAD' '$INITIAL_HEAD'"
assert_blocked "blocks destructive clean with exclude containing n" "git clean --force --exclude=nope"
assert_blocked "blocks interactive clean" "git clean --interactive"
assert_blocked "blocks canonical symbolic-ref update" "git symbolic-ref HEAD refs/heads/safety/example"
assert_blocked "blocks canonical symbolic-ref update with reflog reason" "git symbolic-ref -m reason HEAD refs/heads/safety/example"
assert_blocked "blocks canonical symbolic-ref deletion" "git symbolic-ref --delete refs/remotes/origin/HEAD"
assert_blocked "blocks canonical symbolic-ref short deletion" "git symbolic-ref -d refs/remotes/origin/HEAD"
assert_blocked "blocks canonical symbolic-ref combined deletion flags" "git symbolic-ref -qd refs/remotes/origin/HEAD"
assert_blocked "blocks canonical symbolic-ref unknown options" "git symbolic-ref --bogus refs/remotes/origin/HEAD"
assert_blocked "blocks canonical symbolic-ref without a ref" "git symbolic-ref --short"
assert_blocked "blocks canonical symbolic-ref option terminator" "git symbolic-ref -- refs/remotes/origin/HEAD"
assert_blocked "blocks canonical symbolic-ref second ref after option terminator" "git symbolic-ref -- HEAD refs/heads/safety/example"
assert_allowed "allows gh auth global credential helper config from canonical cwd" "$REPO" \
	"git config --global credential.https://github.com.helper '!gh auth git-credential'"
assert_allowed "allows gh auth global replace-all credential helper config" "$REPO" \
	"git config --global --replace-all credential.helper '!gh auth git-credential'"
assert_blocked "blocks canonical local credential helper config" \
	"git config credential.helper '!gh auth git-credential'"
assert_blocked "blocks canonical global non-credential config write" \
	"git config --global include.path '$TEST_ROOT/unsafe.gitconfig'"
# GH#33066: single-key reads without --get are reads, not canonical mutations.
assert_allowed "allows bare global config key read" "$REPO" "git config --global gpg.format"
assert_allowed "allows bare system config key read" "$REPO" "git config --system core.editor"
assert_allowed "allows bare local config key read" "$REPO" "git config user.signingkey"
assert_allowed "allows file-scoped config key read" "$REPO" "git config --file '$TEST_ROOT/x.gitconfig' user.name"
assert_allowed "allows typed config key read" "$REPO" "git config --type bool commit.gpgsign"
assert_allowed "allows get subcommand read" "$REPO" "git config get user.name"
assert_allowed "allows get subcommand with get options" "$REPO" "git config get --all --show-names user.name"
assert_allowed "allows list subcommand" "$REPO" "git config list --global"
assert_blocked "blocks bare global config write" "git config --global gpg.format ssh"
assert_blocked "blocks typed config write" "git config --type bool commit.gpgsign true"
assert_blocked "blocks file-scoped config write" "git config -f '$TEST_ROOT/x.gitconfig' user.name value"
assert_blocked "blocks config unset" "git config --unset user.name"
assert_blocked "blocks config edit" "git config -e"
assert_blocked "blocks config long edit" "git config --global --edit"
assert_blocked "blocks set subcommand" "git config set user.name value"
assert_blocked "blocks unset subcommand" "git config unset user.name"
assert_blocked "blocks sectionless single positional" "git config edit"
assert_blocked "blocks value option missing its value" "git config user.name --type"
assert_blocked "blocks unknown config option" "git config --bogus user.name"
assert_blocked "blocks get-only option on legacy read" "git config --all user.name"
assert_blocked "blocks list with extra positional" "git config list user.name"
assert_blocked "blocks mutation in a repository with an aidevops project marker" \
	"git -C '$MARKED_REPO' add managed.txt"
assert_allowed "allows git add in an unregistered temp repo with a project marker" "$REPO" \
	"git -C '$UNREGISTERED_REPO' add disposable.txt"
if (cd "$UNREGISTERED_REPO" && PATH="${SCRIPT_DIR}:${TEST_SYS_PATH}" "$SHIM" add disposable.txt) &&
	! git -C "$UNREGISTERED_REPO" diff --cached --quiet -- disposable.txt; then
	pass "PATH shim stages files in an unregistered temp marker repo"
else
	fail "PATH shim stages files in an unregistered temp marker repo"
fi
assert_blocked "blocks marker repository outside temp roots" \
	"git -C '$NON_TEMP_MARKED_REPO' add managed.txt"
# GH#40211: a marker-carrying dependency clone (Composer source package) nested in a
# registered repo's linked worktree is not canonical; a forged parent .git is.
DEPS_LINKED="${NON_TEMP_ROOT}/deps-linked"
git -C "$REPO" worktree add -q -b feature/deps "$DEPS_LINKED"
DEPS_PACKAGE="${DEPS_LINKED}/vendor/acme/pkg"
mkdir -p "$DEPS_PACKAGE"
git -C "$DEPS_PACKAGE" init -q -b main
printf '{}\n' >"${DEPS_PACKAGE}/.aidevops.json"
git -C "$DEPS_PACKAGE" remote add origin "https://example.invalid/acme/pkg.git"
assert_allowed "allows remote set-url in a marker package nested in a registered linked worktree" "$DEPS_PACKAGE" \
	"git remote set-url origin https://example.invalid/acme/pkg-mirror.git"
assert_allowed "allows checkout in a marker package nested in a registered linked worktree" "$DEPS_LINKED" \
	"git -C '$DEPS_PACKAGE' checkout -q -b composer"
FORGED_PARENT="${NON_TEMP_ROOT}/forged-parent"
FORGED_METADATA="${NON_TEMP_ROOT}/forged-metadata/worktrees/forged"
mkdir -p "$FORGED_METADATA" "${FORGED_PARENT}/pkg"
printf 'gitdir: %s\n' "$FORGED_METADATA" >"${FORGED_PARENT}/.git"
printf '%s/.git\n' "$FORGED_PARENT" >"${FORGED_METADATA}/gitdir"
printf '%s/.git\n' "$REPO" >"${FORGED_METADATA}/commondir"
git -C "${FORGED_PARENT}/pkg" init -q -b main
printf '{}\n' >"${FORGED_PARENT}/pkg/.aidevops.json"
assert_blocked "blocks marker repository below a forged linked-worktree parent" \
	"git -C '${FORGED_PARENT}/pkg' remote add origin https://example.invalid/x.git"
git -C "$REPO" worktree remove --force "$DEPS_LINKED"
git -C "$REPO" branch -q -D feature/deps
assert_blocked "blocks git-dir-only mutation targeting a managed canonical repository" \
	"git -C '$PASSWORD_REPO' --git-dir='$REPO/.git' update-ref refs/heads/blocked '$INITIAL_HEAD'"
assert_blocked "blocks git-dir-only mutation targeting a registered separate Git directory" \
	"git -C '$PASSWORD_REPO' --git-dir='$SEPARATE_GIT_DIR' update-ref refs/heads/blocked '$INITIAL_HEAD'"
assert_blocked "blocks an unrelated Git directory from mutating a managed worktree" \
	"git --git-dir='$PASSWORD_REPO/.git' --work-tree='$MARKED_REPO' reset --hard"
assert_blocked "blocks an unrelated Git directory from mutating a marker-managed separate-git-dir worktree" \
	"git --git-dir='$PASSWORD_REPO/.git' --work-tree='$SEPARATE_REPO' reset --hard"
assert_allowed "allows gopass-style Git mutation in an unrelated password store" "$REPO" \
	"git -C '$PASSWORD_REPO' add test-secret.gpg"
if (cd "$REPO" && env PATH="${SCRIPT_DIR}:${TEST_SYS_PATH}" "$SHIM" -C "$PASSWORD_REPO" add test-secret.gpg); then
	if git -C "$PASSWORD_REPO" diff --cached --quiet -- test-secret.gpg; then
		fail "PATH shim permits unrelated password-store mutation"
	else
		pass "PATH shim permits unrelated password-store mutation"
	fi
else
	fail "PATH shim permits unrelated password-store mutation"
fi
printf '{"initialized_repos":null}\n' >"$REPOS_FILE"
assert_allowed "malformed managed-repository registry does not intercept unrelated Git" "$REPO" \
	"git -C '$PASSWORD_REPO' add test-secret.gpg"
printf '{"initialized_repos":[{"path":"~aidevops-user-that-does-not-exist/repo"}]}\n' >"$REPOS_FILE"
assert_allowed "invalid managed-repository path does not intercept unrelated Git" "$REPO" \
	"git -C '$PASSWORD_REPO' add test-secret.gpg"
printf '{"initialized_repos":[{"path":"%s"},{"path":"%s"},{"path":"%s"}]}\n' \
	"$REPO" "$SEPARATE_REPO" "$MARKED_REPO" >"$REPOS_FILE"

if [[ "$(git -C "$REPO" symbolic-ref --short HEAD)" == "main" ]] &&
	[[ "$(git -C "$REPO" rev-parse HEAD)" == "$INITIAL_HEAD" ]] &&
	! git -C "$REPO" show-ref --verify --quiet refs/heads/safety/example; then
	pass "blocked sequence leaves canonical refs unchanged"
else
	fail "blocked sequence leaves canonical refs unchanged"
fi

assert_allowed "allows canonical status" "$REPO" "git status --short"
assert_allowed "allows canonical diff-files query" "$REPO" "git diff-files --name-only"
assert_allowed "allows canonical diff-tree query" "$REPO" \
	"git diff-tree --root --no-commit-id --name-only -r '$INITIAL_HEAD'"
assert_allowed "allows canonical branch listing" "$REPO" "git branch -vv --no-abbrev"
assert_allowed "allows canonical branch pattern listing" "$REPO" "git branch --list 'feature/*'"
assert_allowed "allows canonical branch containment query" "$REPO" "git branch --contains main"
assert_allowed "allows canonical ref format validation" "$REPO" "git check-ref-format --branch feature/valid-ref"
assert_allowed "allows canonical no-index ignore query" "$REPO" "git check-ignore --no-index -v -- node_modules/x"
assert_allowed "allows canonical quiet ignore query" "$REPO" "git check-ignore --quiet -- README.md"
assert_allowed "allows canonical attribute query" "$REPO" "git check-attr -a -- README.md"
assert_allowed "allows canonical mailmap query" "$REPO" "git check-mailmap 'Test <test@example.invalid>'"
assert_allowed "allows canonical ls-remote query" "$REPO" "git ls-remote origin refs/heads/main"
assert_allowed "allows canonical rev-list tag query" "$REPO" "git rev-list -n 1 HEAD"
assert_allowed "allows canonical rev-list count query" "$REPO" "git rev-list --count HEAD"
assert_allowed "allows canonical rev-list root query" "$REPO" "git rev-list --max-parents=0 HEAD"
assert_allowed "allows canonical symbolic-ref query" "$REPO" "git symbolic-ref refs/remotes/origin/HEAD"
assert_allowed "allows canonical short symbolic-ref query" "$REPO" "git symbolic-ref --short refs/remotes/origin/HEAD"
assert_allowed "allows reordered canonical symbolic-ref query flags" "$REPO" "git symbolic-ref refs/remotes/origin/HEAD --quiet --short"
assert_allowed "allows canonical non-recursive symbolic-ref query" "$REPO" "git symbolic-ref --no-recurse refs/remotes/origin/HEAD"
assert_allowed "allows canonical bundle verification" "$REPO" "git bundle verify '$TEST_ROOT/commits.bundle'"
assert_allowed "allows quiet canonical bundle verification" "$REPO" "git bundle verify --quiet '$TEST_ROOT/commits.bundle'"
assert_allowed "allows canonical stdin hashing" "$REPO" "git hash-object --stdin"
assert_allowed "allows canonical stdin path hashing" "$REPO" "git hash-object --stdin-paths"
assert_allowed "allows canonical path hashing" "$REPO" "git hash-object README.md"
assert_allowed "allows canonical option-like path hashing after terminator" "$REPO" "git hash-object -- -w"
assert_allowed "allows canonical worktree creation" "$REPO" "git worktree add '$LINKED' -b feature/example"

PROSPECTIVE_CONTEXT=$(mktemp -d "${TEST_ROOT}/aidevops-prospective-todo.XXXXXX")
PROSPECTIVE_REPO="${PROSPECTIVE_CONTEXT}/repository.git"
git -C "$PROSPECTIVE_CONTEXT" init --bare -q repository.git
assert_allowed_with_temp_root "allows the pinned merge-tree probe in its isolated bare temp repo" \
	"$PROSPECTIVE_REPO" "git merge-tree --write-tree '$INITIAL_HEAD' '$INITIAL_HEAD'"
assert_allowed "allows unrelated writes in an unmanaged isolated bare temp repo" \
	"$REPO" "git -C '$PROSPECTIVE_REPO' update-ref refs/heads/main '$INITIAL_HEAD'"

git -C "$REPO" worktree add -q -b feature/example "$LINKED"
assert_allowed "allows linked-worktree version flag" "$LINKED" "git --version"
assert_allowed "allows version flag with linked -C target" "$REPO" "git -C '$LINKED' --version"
assert_allowed "allows version flag with repeated -C targets" "$REPO" "git -C '$TEST_ROOT' -C linked --version"
NATIVE_VERSION=$(git --version)
for VERSION_CWD in "$REPO" "$LINKED"; do
	VERSION_RC=0
	VERSION_OUTPUT=$(cd "$VERSION_CWD" && env PATH="${SCRIPT_DIR}:${TEST_SYS_PATH}" "$SHIM" --version 2>&1) || VERSION_RC=$?
	TARGET_VERSION_RC=0
	TARGET_VERSION_OUTPUT=$(cd "$VERSION_CWD" && env PATH="${SCRIPT_DIR}:${TEST_SYS_PATH}" "$SHIM" -C "$LINKED" --version 2>&1) || TARGET_VERSION_RC=$?
	if [[ "$VERSION_RC" -eq 0 && "$TARGET_VERSION_RC" -eq 0 && "$VERSION_OUTPUT" == "$NATIVE_VERSION" && "$TARGET_VERSION_OUTPUT" == "$NATIVE_VERSION" ]]; then
		pass "PATH shim preserves native version output and status from ${VERSION_CWD##*/}"
	else
		fail "PATH shim preserves native version output and status from ${VERSION_CWD##*/} (rc=$VERSION_RC target_rc=$TARGET_VERSION_RC)"
	fi
done
NATIVE_MISSING_RC=0
git -C "$TEST_ROOT/missing" --version >/dev/null 2>&1 || NATIVE_MISSING_RC=$?
SHIM_MISSING_RC=0
env PATH="${SCRIPT_DIR}:${TEST_SYS_PATH}" "$SHIM" -C "$TEST_ROOT/missing" --version >/dev/null 2>&1 || SHIM_MISSING_RC=$?
if [[ "$NATIVE_MISSING_RC" -ne 0 && "$SHIM_MISSING_RC" -eq "$NATIVE_MISSING_RC" ]]; then
	pass "PATH shim preserves native invalid version target exit status"
else
	fail "PATH shim preserves native invalid version target exit status (native_rc=$NATIVE_MISSING_RC shim_rc=$SHIM_MISSING_RC)"
fi
git init --bare -q "$SNAPSHOT_REPO"
assert_allowed "allows an isolated snapshot repository to index a linked worktree" "$REPO" \
	"git --git-dir='$SNAPSHOT_REPO' --work-tree='$LINKED' add --all --sparse"

# GH#36442: OpenCode snapshots write private metadata, not the canonical index.
export XDG_DATA_HOME="${TEST_ROOT}/data"
OPENCODE_SNAPSHOT="${XDG_DATA_HOME}/opencode/snapshot/project"
mkdir -p "$OPENCODE_SNAPSHOT"
git init --bare -q "$OPENCODE_SNAPSHOT"
for SNAPSHOT_COMMAND in "add ." "add --all --sparse" "write-tree" "gc --prune=7.days" "prune"; do
	assert_allowed "allows private OpenCode snapshot $SNAPSHOT_COMMAND" "$REPO" \
		"git --git-dir '$OPENCODE_SNAPSHOT' --work-tree '$REPO' $SNAPSHOT_COMMAND"
done
assert_allowed "allows OpenCode snapshot equals options and safe config" "$REPO" \
	"git -c core.autocrlf=false --git-dir='$OPENCODE_SNAPSHOT' --work-tree='$REPO' add ."
assert_allowed "allows OpenCode V2 snapshot init" "$REPO" \
	"git --git-dir '${XDG_DATA_HOME}/opencode/snapshot/proj-init' --work-tree '$REPO' init"
ln -s "$XDG_DATA_HOME" "$TEST_ROOT/symlink-data-home"
XDG_DATA_HOME="$TEST_ROOT/symlink-data-home" assert_allowed "allows OpenCode V2 snapshot init through symlinked XDG_DATA_HOME" "$REPO" \
	"git --git-dir '${TEST_ROOT}/symlink-data-home/opencode/snapshot/proj-init' --work-tree '$REPO' init"
assert_blocked "blocks snapshot-style init outside OpenCode storage" \
	"git --git-dir='$TEST_ROOT/redir.git' --work-tree='$REPO' init -q"
assert_blocked "blocks snapshot outside OpenCode storage" \
	"git --git-dir='$SNAPSHOT_REPO' --work-tree='$REPO' add ."
assert_blocked "blocks canonical git-dir snapshot impersonation" \
	"git --git-dir='$REPO/.git' --work-tree='$REPO' add ."
assert_blocked "blocks snapshot checkout mutation" \
	"git --git-dir='$OPENCODE_SNAPSHOT' --work-tree='$REPO' read-tree -mu HEAD"
assert_blocked "blocks snapshot add renormalization" \
	"git --git-dir='$OPENCODE_SNAPSHOT' --work-tree='$REPO' add --renormalize ."
assert_blocked "blocks snapshot config redirection" \
	"git -c core.worktree='$REPO' --git-dir='$OPENCODE_SNAPSHOT' --work-tree='$REPO' add ."
ln -s "$REPO/.git" "${XDG_DATA_HOME}/opencode/snapshot/canonical-alias"
assert_blocked "blocks snapshot symlink to canonical metadata" \
	"git --git-dir='${XDG_DATA_HOME}/opencode/snapshot/canonical-alias' --work-tree='$REPO' add ."
assert_blocked "blocks symlinked snapshot init target" \
	"git --git-dir='${XDG_DATA_HOME}/opencode/snapshot/canonical-alias/x' --work-tree='$REPO' init"
assert_blocked "blocks symlink dotdot snapshot init escape" \
	"git --git-dir='${XDG_DATA_HOME}/opencode/snapshot/canonical-alias/../proj-escape' --work-tree='$REPO' init"
LINKED_SNAPSHOT_GIT_DIR=$(git -C "$LINKED" rev-parse --path-format=absolute --git-dir)
ln -s "$LINKED_SNAPSHOT_GIT_DIR" "${XDG_DATA_HOME}/opencode/snapshot/linked-alias"
assert_blocked "blocks snapshot symlink to linked metadata" \
	"git --git-dir='${XDG_DATA_HOME}/opencode/snapshot/linked-alias' --work-tree='$REPO' add ."
ln -s "$REPO/.git/index" "$OPENCODE_SNAPSHOT/index"
assert_blocked "blocks snapshot index symlink to canonical index" \
	"git --git-dir='$OPENCODE_SNAPSHOT' --work-tree='$REPO' add ."
rm "$OPENCODE_SNAPSHOT/index"
ln "$REPO/.git/index" "$OPENCODE_SNAPSHOT/index"
assert_blocked "blocks snapshot hardlink to canonical index" \
	"git --git-dir='$OPENCODE_SNAPSHOT' --work-tree='$REPO' add ."
rm "$OPENCODE_SNAPSHOT/index"
ln -s "$REPO/.git/objects" "$OPENCODE_SNAPSHOT/objects/00"
assert_blocked "blocks nested snapshot object fanout symlink" \
	"git --git-dir='$OPENCODE_SNAPSHOT' --work-tree='$REPO' add ."
rm "$OPENCODE_SNAPSHOT/objects/00"
rmdir "$OPENCODE_SNAPSHOT/objects/pack"
ln -s "$REPO/.git/objects/pack" "$OPENCODE_SNAPSHOT/objects/pack"
assert_blocked "blocks nested snapshot pack symlink" \
	"git --git-dir='$OPENCODE_SNAPSHOT' --work-tree='$REPO' gc"
rm "$OPENCODE_SNAPSHOT/objects/pack"
mkdir "$OPENCODE_SNAPSHOT/objects/pack"
mkdir -p "$TEST_ROOT/redirected/opencode"
ln -s "${XDG_DATA_HOME}/opencode/snapshot" "$TEST_ROOT/redirected/opencode/snapshot"
XDG_DATA_HOME="$TEST_ROOT/redirected" assert_blocked "blocks redirected snapshot root" \
	"git --git-dir='$OPENCODE_SNAPSHOT' --work-tree='$REPO' add ."
XDG_DATA_HOME="$TEST_ROOT/redirected" assert_blocked "blocks redirected snapshot root init" \
	"git --git-dir='$TEST_ROOT/redirected/opencode/snapshot/proj-init' --work-tree='$REPO' init"
OTHER_SNAPSHOT_COMMON="${XDG_DATA_HOME}/opencode/snapshot/other-canonical"
git init -q --separate-git-dir "$OTHER_SNAPSHOT_COMMON" "$TEST_ROOT/other-canonical"
printf '{"initialized_repos":[{"path":"%s"},{"path":"%s"},{"path":"%s"},{"path":"%s"}]}\n' \
	"$REPO" "$SEPARATE_REPO" "$MARKED_REPO" "$TEST_ROOT/other-canonical" >"$REPOS_FILE"
assert_blocked "blocks another registered canonical common dir inside snapshot root" \
	"git --git-dir='$OTHER_SNAPSHOT_COMMON' --work-tree='$REPO' add ."
GIT_INDEX_FILE="$REPO/.git/index" assert_blocked "blocks inherited snapshot index override" \
	"git --git-dir='$OPENCODE_SNAPSHOT' --work-tree='$REPO' add ."
git --git-dir "$OPENCODE_SNAPSHOT" config gc.repackFilter blob:none
git --git-dir "$OPENCODE_SNAPSHOT" config gc.repackFilterTo "$REPO/.git/objects/pack/export"
assert_blocked "blocks snapshot GC configured to export packs outside private storage" \
	"git --git-dir='$OPENCODE_SNAPSHOT' --work-tree='$REPO' gc"
git --git-dir "$OPENCODE_SNAPSHOT" config --unset gc.repackFilter
git --git-dir "$OPENCODE_SNAPSHOT" config --unset gc.repackFilterTo
CANONICAL_INDEX_BEFORE=$(git hash-object "$REPO/.git/index")
SNAPSHOT_README_BLOB=$(git hash-object "$REPO/README.md")
SNAPSHOT_TREE_FILE="${TEST_ROOT}/snapshot-tree"
if (cd "$REPO" && PATH="${SCRIPT_DIR}:${TEST_SYS_PATH}" "$SHIM" --git-dir "$OPENCODE_SNAPSHOT" --work-tree "$REPO" add .) &&
	(cd "$REPO" && PATH="${SCRIPT_DIR}:${TEST_SYS_PATH}" "$SHIM" --git-dir "$OPENCODE_SNAPSHOT" --work-tree "$REPO" write-tree >"$SNAPSHOT_TREE_FILE") &&
	(cd "$REPO" && PATH="${SCRIPT_DIR}:${TEST_SYS_PATH}" "$SHIM" --git-dir "$OPENCODE_SNAPSHOT" --work-tree "$REPO" gc --prune=7.days) &&
	[[ "$(git --git-dir "$OPENCODE_SNAPSHOT" ls-files --stage -- README.md | awk '{print $2}')" == "$SNAPSHOT_README_BLOB" ]] &&
	git --git-dir "$OPENCODE_SNAPSHOT" cat-file -e "$(<"$SNAPSHOT_TREE_FILE")^{tree}" &&
	[[ "$(git hash-object "$REPO/.git/index")" == "$CANONICAL_INDEX_BEFORE" && "$(git -C "$REPO" rev-parse HEAD)" == "$INITIAL_HEAD" ]]; then
	pass "PATH shim executes snapshot lifecycle without touching canonical index or HEAD"
else
	fail "PATH shim executes snapshot lifecycle without touching canonical index or HEAD"
fi
# GH#42714: keep the original unconfined native control. Classification alone
# must never authorize v2; the separate shim test exercises bound execution.
if python3 - "$REPO" "$OPENCODE_SNAPSHOT" "$NATIVE_GIT" "$GUARD" <<'PY'; then
import hashlib
import os
from pathlib import Path
import shlex
import shutil
import subprocess
import sys

repo, store, native, guard = map(Path, sys.argv[1:])
prefix = ["--git-dir", str(store), "--work-tree", str(repo)]
update = ["update-index", "--add", "--remove", "--replace", "-z", "--stdin"]
index = store / "index.opencode-123456789-123-abc"
env = dict(os.environ, GIT_INDEX_FILE=str(index))

def run(args, *, data=None, environment=env, executable=native):
    return subprocess.run([str(executable), *prefix, *args], cwd=repo,
                          env=environment, input=data, capture_output=True, check=True).stdout

def permitted(args, expected, environment=env):
    command = shlex.join(["git", *prefix, *args])
    result = subprocess.run([sys.executable, str(guard), "--cwd", str(repo),
                             "--command", command], env=environment, capture_output=True)
    assert result.returncode == (0 if expected else 42), (command, result.stderr)

def contents(root):
    return {str(p.relative_to(root)): hashlib.sha256(p.read_bytes()).hexdigest()
            for p in root.rglob("*") if p.is_file()}

def capture(mode, text):
    file = repo / "v2-capture.txt"
    file.write_text(text)
    before = contents(repo)
    if mode == "link":
        os.link(store / "index", index)
    elif mode == "copy":
        shutil.copy2(store / "index", index)
    old_index = (store / "index").read_bytes()
    permitted(update, False)
    run(update, data=b"v2-capture.txt\0")
    assert (store / "index").read_bytes() == old_index
    assert not Path(str(index) + ".lock").exists()
    tree = run(["write-tree"]).decode().strip()
    actual = run(["show", tree + ":v2-capture.txt"], executable=native)
    assert actual.decode() == text
    os.replace(index, store / "index")
    assert contents(repo) == before, "capture changed checkout files, indexes, objects or refs"
    return tree

first = capture("missing", "initial\n")
second = capture("copy", "first\n")
third = capture("link", "second\n")
assert len({first, second, third}) == 3
permitted(["update-index", "--no-split-index"], False, dict(os.environ))
run(["update-index", "--no-split-index"], environment=dict(os.environ))
permitted(["update-index", "--force-remove", "-z", "--stdin"], False)
run(["update-index", "--force-remove", "-z", "--stdin"], data=b"v2-capture.txt\0")
permitted(["write-tree"], False)
run(["write-tree"])
index.unlink()
for args in (["update-index"], ["update-index", "--index-info"],
             [*update, "--really-refresh"], ["write-tree", "--prefix=escape"]):
    permitted(args, False)
permitted(update, False, dict(env, GIT_INDEX_FILE=str(repo / ".git/index")))
permitted(update, False, dict(env, GIT_INDEX_FILE=str(store / "arbitrary")))
permitted(update, False, dict(env, GIT_OBJECT_DIRECTORY=str(repo / ".git/objects")))
permitted(update, False, dict(env, GIT_CONFIG_COUNT="1", GIT_CONFIG_KEY_0="core.worktree",
                              GIT_CONFIG_VALUE_0=str(repo)))
index.symlink_to(repo / ".git/index")
permitted(update, False)
index.unlink()
os.link(repo / ".git/index", index)
permitted(update, False)
index.unlink()
os.link(store / "index", index)
outside = repo.parent / "external-index-alias"
os.link(index, outside)
permitted(update, False)  # Internal pair plus an external alias is still unsafe.
outside.unlink()
permitted(update, False)
index.unlink()
lock = Path(str(index) + ".lock")
lock.symlink_to(repo / ".git/index")
permitted(update, False)
lock.unlink()
run(["config", "core.fsmonitor", "unsafe-monitor"], executable=native, environment=dict(os.environ))
permitted(update, False)
run(["config", "--unset", "core.fsmonitor"], executable=native, environment=dict(os.environ))
# Replacing and restoring a store member must not grant v2 eligibility.
objects = store / "objects"
saved = store / "saved-objects"
objects.rename(saved)
objects.symlink_to(repo / ".git/objects", target_is_directory=True)
permitted(update, False)
objects.unlink()
saved.rename(objects)
permitted(update, False)
# Model a private-storage preflight followed by separate execution. No number
# of unbound inventory checks can prevent this deterministic post-check swap.
# Native Git is deliberate here: the actual guard still denies this v2 call.
assert not any(p.is_symlink() for p in store.rglob("*"))
before_objects = contents(repo / ".git/objects")
objects.rename(saved)
objects.symlink_to(repo / ".git/objects", target_is_directory=True)
(repo / "v2-capture.txt").write_text("post-approval member swap\n")
run(update, data=b"v2-capture.txt\0", executable=native)
assert contents(repo / ".git/objects") != before_objects
objects.unlink()
saved.rename(objects)
index.unlink()
print("SECURITY REPRODUCER: native execution after private preflight can write through a swapped object member; guard remains fail-closed")
(repo / "v2-capture.txt").unlink()
print("native v2 lifecycle verified: missing index, copy, internal hardlink, refresh, valid consecutive trees, private locks and unchanged checkout during capture")
PY
	pass "native v2 reproducer and fail-closed guard controls"
else
	fail "native v2 reproducer and fail-closed guard controls"
fi
if python3 "$SCRIPT_DIR/tests/test-canonical-git-capture.py" "$NATIVE_GIT"; then
	pass "bound private v2 capture and isolation controls"
else
	fail "bound private v2 capture and isolation controls"
fi
assert_allowed "allows canonical linked worktree removal" "$REPO" "git worktree remove --force '$LINKED'"
assert_allowed "allows canonical linked worktree removal with option terminator" "$REPO" "git worktree remove -f -- '$LINKED'"
assert_allowed "resolves removal target after -C" "$TEST_ROOT" "git -C repo worktree remove ../linked"
assert_allowed "resolves removal target after chained -C" "$TEST_ROOT" "git -C linked -C ../repo worktree remove ../linked"
assert_allowed "preserves absolute removal target after -C" "$TEST_ROOT" "git -C repo worktree remove '$LINKED'"
assert_allowed "preserves relative removal target without -C" "$REPO" "git worktree remove ../linked"
assert_blocked "blocks canonical worktree removal of canonical root" "git worktree remove --force '$REPO'"
assert_blocked "blocks canonical worktree removal with unsupported options" "git worktree remove --force --expire now '$LINKED'"
assert_allowed "allows normal Git mutation in linked worktree" "$LINKED" "git switch -c feature/linked-child"
assert_allowed "allows rev-list query in linked worktree" "$LINKED" "git rev-list --count HEAD"
LINKED_GIT_DIR=$(git -C "$LINKED" rev-parse --path-format=absolute --git-dir)
assert_blocked "blocks linked-worktree metadata from mutating the canonical worktree" \
	"git --git-dir='$LINKED_GIT_DIR' --work-tree='$REPO' reset --hard"
assert_allowed "allows canonical git archive to stdout" "$REPO" "git archive --format=tar HEAD -- README.md"
assert_blocked "blocks canonical git archive --output" "git archive --output='$REPO/out.tar' HEAD"
assert_blocked "blocks canonical git archive -o" "git archive -o '$REPO/out.tar' HEAD"
assert_blocked "blocks canonical git archive --exec option-value bypass" "git archive --exec -- --output=README.md HEAD"
assert_blocked "blocks canonical git archive abbreviated --out" "git archive --out=README.md HEAD"
assert_blocked "blocks canonical git stash show --output" "git stash show --output=README.md"
assert_allowed "allows canonical git stash list" "$REPO" "git stash list"
assert_allowed "allows canonical git stash show" "$REPO" "git stash show"
assert_blocked "blocks canonical git stash push" "git stash push -m x"
assert_blocked "blocks canonical bare git stash" "git stash"
assert_blocked "blocks canonical git stash drop" "git stash drop"
assert_blocked "blocks canonical git worktree repair" "git worktree repair"
REPAIR_OUTPUT=$(python3 "$GUARD" --cwd "$REPO" --command "git worktree repair" 2>&1 || true)
if [[ "$REPAIR_OUTPUT" == *"canonical-recovery-helper.sh"*" repair-worktrees"* ]]; then
	pass "worktree repair block message names the recovery helper"
else
	fail "worktree repair block message names the recovery helper (output=$REPAIR_OUTPUT)"
fi
# GH#40213: shared worktree metadata mutations stay blocked from linked worktrees.
for wt_cmd in "git worktree repair" "git worktree prune" "git worktree move a b" "git worktree lock ."; do
	assert_blocked "blocks linked-worktree '$wt_cmd'" "$wt_cmd" "$LINKED"
done
assert_allowed "allows linked-worktree git worktree list" "$LINKED" "git worktree list"
assert_allowed "allows linked-worktree git worktree add" "$LINKED" "git worktree add $TEST_ROOT/gh40213-new -b gh40213-branch"
if python3 - "$SCRIPT_DIR" <<'PY'; then
import sys
from unittest.mock import patch

sys.path.insert(0, sys.argv[1])
import canonical_git_policy as policy

for canonical, dispatch in (
    (False, '_classify_linked_operation'),
    (True, '_classify_canonical_operation'),
):
    with patch.object(policy, '_is_canonical', return_value=canonical), patch.object(
        policy, dispatch, side_effect=RuntimeError('Git probe timed out')
    ):
        assert policy.classify_git_argv(
            ['worktree', 'remove', '../linked'], '.', 'git'
        ) == (False, 'Git probe timed out')
PY
	pass "converts linked and canonical dispatch probe failures to policy denials"
else
	fail "converts linked and canonical dispatch probe failures to policy denials"
fi
# GH#39722: direct canonical gc stays blocked and points to the audited helper.
assert_blocked "blocks canonical git gc" "git gc --auto"
assert_blocked "blocks canonical git maintenance run" "git maintenance run --task=gc"
GC_OUTPUT=$(python3 "$GUARD" --cwd "$REPO" --command "git gc --auto" 2>&1 || true)
if [[ "$GC_OUTPUT" == *"canonical-recovery-helper.sh"*" maintenance-gc"* ]]; then
	pass "canonical gc block message names the maintenance-gc helper"
else
	fail "canonical gc block message names the maintenance-gc helper (output=$GC_OUTPUT)"
fi
if [[ "$REPAIR_OUTPUT" != *"maintenance-gc"* ]]; then
	pass "non-maintenance block message omits maintenance-gc guidance"
else
	fail "non-maintenance block message omits maintenance-gc guidance"
fi
assert_allowed "allows the maintenance-gc recovery helper path" "$REPO" \
	"'${RECOVERY_HELPER}' maintenance-gc --repo '$REPO' --apply"
# GH#40596: reflog queries are read-only; expiry and deletion stay blocked.
assert_allowed "allows canonical reflog show" "$REPO" "git reflog show --format=%H refs/heads/main"
assert_allowed "allows canonical implicit reflog show" "$REPO" "git reflog -n 5"
assert_allowed "allows canonical reflog exists" "$REPO" "git reflog exists refs/heads/main"
assert_allowed "allows canonical bare reflog" "$REPO" "git reflog"
assert_blocked "blocks canonical reflog expire" "git reflog expire --stale-fix --all"
assert_blocked "blocks canonical reflog delete" "git reflog delete refs/heads/main@{0}"
assert_blocked "blocks canonical reflog expire after a leading option" "git reflog -n1 expire --all"
assert_blocked "blocks canonical unknown reflog subcommand" "git reflog rewrite refs/heads/main"

git -C "$REPO" symbolic-ref refs/remotes/origin/HEAD refs/remotes/origin/develop
DEFAULT_BRANCH=$(
	unset -f git
	export PATH="${SCRIPT_DIR}:${TEST_SYS_PATH}"
	# shellcheck source=/dev/null
	source "${SCRIPT_DIR}/pulse-canonical-maintenance.sh"
	_get_default_branch_for_repo "$REPO"
)
if [[ "$DEFAULT_BRANCH" == "develop" ]]; then
	pass "deployed shim lets pulse resolve a non-main default branch"
else
	fail "deployed shim lets pulse resolve a non-main default branch (output=$DEFAULT_BRANCH)"
fi

if (cd "$REPO" && PATH="${SCRIPT_DIR}:${TEST_SYS_PATH}" "$SHIM" symbolic-ref refs/remotes/origin/HEAD refs/remotes/origin/unsafe >/dev/null 2>&1) ||
	(cd "$REPO" && PATH="${SCRIPT_DIR}:${TEST_SYS_PATH}" "$SHIM" symbolic-ref --delete refs/remotes/origin/HEAD >/dev/null 2>&1); then
	fail "PATH shim blocks symbolic-ref mutation before execution"
elif [[ "$(git -C "$REPO" symbolic-ref --short refs/remotes/origin/HEAD)" == "origin/develop" ]]; then
	pass "PATH shim blocks symbolic-ref mutation before execution"
else
	fail "PATH shim left canonical symbolic ref changed"
fi

VALID_REF_RC=0
INVALID_REF_RC=0
NATIVE_INVALID_REF_RC=0
git check-ref-format --branch "invalid ref" >/dev/null 2>&1 || NATIVE_INVALID_REF_RC=$?
(cd "$REPO" && PATH="${SCRIPT_DIR}:${TEST_SYS_PATH}" "$SHIM" check-ref-format --branch feature/valid-ref >/dev/null) || VALID_REF_RC=$?
(cd "$REPO" && PATH="${SCRIPT_DIR}:${TEST_SYS_PATH}" "$SHIM" check-ref-format --branch "invalid ref" >/dev/null 2>&1) || INVALID_REF_RC=$?
if [[ "$VALID_REF_RC" -eq 0 && "$NATIVE_INVALID_REF_RC" -ne 0 && "$INVALID_REF_RC" -eq "$NATIVE_INVALID_REF_RC" ]]; then
	pass "PATH shim preserves native ref format validation"
else
	fail "PATH shim preserves native ref format validation (valid_rc=${VALID_REF_RC}, invalid_rc=${INVALID_REF_RC}, native_invalid_rc=${NATIVE_INVALID_REF_RC})"
fi

# GH#33858: child build tools probe ignore rules from canonical checkouts and
# must see native check-ignore results, not the guard's block code.
printf 'node_modules/\n' >>"${REPO}/.git/info/exclude"
IGNORED_RC=0
TRACKED_RC=0
IGNORED_OUTPUT=$(cd "$REPO" && PATH="${SCRIPT_DIR}:${TEST_SYS_PATH}" "$SHIM" check-ignore --no-index -v -- node_modules/x 2>&1) || IGNORED_RC=$?
(cd "$REPO" && PATH="${SCRIPT_DIR}:${TEST_SYS_PATH}" "$SHIM" check-ignore --quiet -- README.md >/dev/null 2>&1) || TRACKED_RC=$?
if [[ "$IGNORED_RC" -eq 0 && "$IGNORED_OUTPUT" == *"node_modules/"* && "$TRACKED_RC" -eq 1 ]]; then
	pass "PATH shim preserves native check-ignore results"
else
	fail "PATH shim preserves native check-ignore results (ignored_rc=${IGNORED_RC}, tracked_rc=${TRACKED_RC}, output=${IGNORED_OUTPUT})"
fi

if (cd "$REPO" && PATH="${SCRIPT_DIR}:$PATH" "$SHIM" switch --detach main >/dev/null 2>&1); then
	fail "PATH shim blocks canonical detached switch"
else
	[[ "$(git -C "$REPO" branch --show-current)" == "main" ]] && pass "PATH shim blocks canonical detached switch before execution" || fail "PATH shim changed canonical HEAD"
fi
if (cd "$LINKED" && PATH="${SCRIPT_DIR}:$PATH" "$SHIM" switch -q -c feature/linked-child); then
	pass "PATH shim allows linked-worktree branch mutation"
else
	fail "PATH shim allows linked-worktree branch mutation"
fi

SHIM_BIN="${TEST_ROOT}/bin"
mkdir -p "$SHIM_BIN"
ln -s "$SHIM" "${SHIM_BIN}/git"
if (cd "$REPO" && env PATH="${SHIM_BIN}:${TEST_SYS_PATH}" git status --short >/dev/null); then
	pass "deployed symlink shim resolves policy engine"
else
	fail "deployed symlink shim resolves policy engine"
fi
HASH_INPUT="canonical hash-object read-only fixture $RANDOM"
printf '%s\n' "$HASH_INPUT" >"${REPO}/hash-input.txt"
EXPECTED_STDIN_HASH=$(printf '%s' "$HASH_INPUT" | "$NATIVE_GIT" hash-object --stdin)
EXPECTED_PATH_HASH=$("$NATIVE_GIT" -C "$REPO" hash-object hash-input.txt)
COUNT_OUTPUT=$("$NATIVE_GIT" -C "$REPO" count-objects)
OBJECT_COUNT_BEFORE=${COUNT_OUTPUT%% *}
SHIM_STDIN_HASH=$(printf '%s' "$HASH_INPUT" | (cd "$REPO" && env PATH="${SHIM_BIN}:${TEST_SYS_PATH}" git hash-object --stdin))
SHIM_PATH_HASH=$(cd "$REPO" && env PATH="${SHIM_BIN}:${TEST_SYS_PATH}" git hash-object hash-input.txt)
if [[ "$SHIM_STDIN_HASH" == "$EXPECTED_STDIN_HASH" && "$SHIM_PATH_HASH" == "$EXPECTED_PATH_HASH" ]]; then
	pass "deployed symlink shim allows read-only content and path hashing"
else
	fail "deployed symlink shim preserves native read-only hash-object output"
fi
WRITE_OUTPUT=$(printf '%s' "blocked hash-object write $RANDOM" | (cd "$REPO" && env PATH="${SHIM_BIN}:${TEST_SYS_PATH}" git hash-object -w --stdin) 2>&1)
WRITE_RC=$?
COUNT_OUTPUT=$("$NATIVE_GIT" -C "$REPO" count-objects)
OBJECT_COUNT_AFTER=${COUNT_OUTPUT%% *}
if [[ "$WRITE_RC" -eq 42 && "$WRITE_OUTPUT" == *"BLOCKED by canonical Git guard"* && "$OBJECT_COUNT_AFTER" == "$OBJECT_COUNT_BEFORE" && "$(git -C "$REPO" rev-parse HEAD)" == "$INITIAL_HEAD" ]]; then
	pass "deployed symlink shim blocks hash-object writes without changing objects or refs"
else
	fail "deployed symlink shim blocks hash-object writes without changing objects or refs (rc=$WRITE_RC objects=${OBJECT_COUNT_BEFORE}->${OBJECT_COUNT_AFTER})"
fi
if (cd "$REPO" && env PATH="${SHIM_BIN}:${TEST_SYS_PATH}" git switch --detach main >/dev/null 2>&1); then
	fail "deployed symlink shim blocks canonical mutation"
else
	[[ "$("$NATIVE_GIT" -C "$REPO" branch --show-current)" == "main" ]] && pass "deployed symlink shim blocks canonical mutation" || fail "symlink shim changed canonical HEAD"
fi

OLD_BUNDLE="${TEST_ROOT}/.aidevops/runtime-bundles/old/agents/scripts"
NEW_BUNDLE="${TEST_ROOT}/.aidevops/runtime-bundles/new/agents/scripts"
mkdir -p "$OLD_BUNDLE" "$NEW_BUNDLE"
cp "$SHIM" "${OLD_BUNDLE}/git"
cp "$SHIM" "${NEW_BUNDLE}/git"
ln -s "$GUARD" "${OLD_BUNDLE}/canonical-git-command-guard.py"
ln -s "$GUARD" "${NEW_BUNDLE}/canonical-git-command-guard.py"
ln -s "${SCRIPT_DIR}/canonical_git_policy.py" "${OLD_BUNDLE}/canonical_git_policy.py"
ln -s "${SCRIPT_DIR}/canonical_git_policy.py" "${NEW_BUNDLE}/canonical_git_policy.py"
ln -s "${SCRIPT_DIR}/canonical_git_snapshot.py" "${OLD_BUNDLE}/canonical_git_snapshot.py"
ln -s "${SCRIPT_DIR}/canonical_git_snapshot.py" "${NEW_BUNDLE}/canonical_git_snapshot.py"
ln -s "${SCRIPT_DIR}/canonical_git_invocation.py" "${OLD_BUNDLE}/canonical_git_invocation.py"
ln -s "${SCRIPT_DIR}/canonical_git_invocation.py" "${NEW_BUNDLE}/canonical_git_invocation.py"
ln -s "${SCRIPT_DIR}/canonical_git_readonly.py" "${OLD_BUNDLE}/canonical_git_readonly.py"
ln -s "${SCRIPT_DIR}/canonical_git_readonly.py" "${NEW_BUNDLE}/canonical_git_readonly.py"
ln -s "${SCRIPT_DIR}/canonical_git_ref_queries.py" "${OLD_BUNDLE}/canonical_git_ref_queries.py"
ln -s "${SCRIPT_DIR}/canonical_git_ref_queries.py" "${NEW_BUNDLE}/canonical_git_ref_queries.py"
ln -s "${SCRIPT_DIR}/canonical_git_config.py" "${OLD_BUNDLE}/canonical_git_config.py"
ln -s "${SCRIPT_DIR}/canonical_git_config.py" "${NEW_BUNDLE}/canonical_git_config.py"
ln -s "${SCRIPT_DIR}/canonical_git_management.py" "${OLD_BUNDLE}/canonical_git_management.py"
ln -s "${SCRIPT_DIR}/canonical_git_management.py" "${NEW_BUNDLE}/canonical_git_management.py"
ln -s "${SCRIPT_DIR}/canonical_git_repository.py" "${OLD_BUNDLE}/canonical_git_repository.py"
ln -s "${SCRIPT_DIR}/canonical_git_repository.py" "${NEW_BUNDLE}/canonical_git_repository.py"
ln -s "${SCRIPT_DIR}/canonical_shell_parser.py" "${OLD_BUNDLE}/canonical_shell_parser.py"
ln -s "${SCRIPT_DIR}/canonical_shell_parser.py" "${NEW_BUNDLE}/canonical_shell_parser.py"
for bundle in "$OLD_BUNDLE" "$NEW_BUNDLE"; do
	ln -s "${SCRIPT_DIR}/runtime-env.sh" "${bundle}/runtime-env.sh"
	ln -s "${SCRIPT_DIR}/native_git.py" "${bundle}/native_git.py"
done
if (cd "$REPO" && env PATH="${OLD_BUNDLE}:${NEW_BUNDLE}:${TEST_SYS_PATH}" "${OLD_BUNDLE}/git" status --short >/dev/null); then
	pass "runtime-bundle shim skips every aidevops shim generation"
else
	fail "runtime-bundle shim skips every aidevops shim generation"
fi

REENTRY_OUTPUT=$(env AIDEVOPS_CANONICAL_GIT_GUARD_ACTIVE=1 "$SHIM" status 2>&1)
REENTRY_RC=$?
if [[ "$REENTRY_RC" -eq 126 && "$REENTRY_OUTPUT" == *"recursive aidevops Git shim invocation"* ]]; then
	pass "recursive shim re-entry fails immediately with bounded diagnostic"
else
	fail "recursive shim re-entry is blocked (rc=$REENTRY_RC output=$REENTRY_OUTPUT)"
fi

# GH#41800: pure read-only argv skips the Python cold start; everything else
# still reaches the policy engine. Stubs record which path ran: python3 logs
# and allows, the native-Git override logs its argv and succeeds.
ROUTE_LOG="${TEST_ROOT}/route.log"
ROUTE_PY_DIR="${TEST_ROOT}/route-python"
ROUTE_GIT="${TEST_ROOT}/route-git/git"
NO_PYTHON_DIR="${TEST_ROOT}/no-python"
mkdir -p "$ROUTE_PY_DIR" "${ROUTE_GIT%/*}" "$NO_PYTHON_DIR"
# shellcheck disable=SC2016 # Expanded by the stub scripts at run time.
{
	printf '#!%s\n' "$NATIVE_BASH"
	printf '%s\n' 'printf "python3\n" >>"$ROUTE_LOG"' 'exit 0'
} >"${ROUTE_PY_DIR}/python3"
# shellcheck disable=SC2016 # Expanded by the stub scripts at run time.
{
	printf '#!%s\n' "$NATIVE_BASH"
	printf '%s\n' '{ printf "git"; printf " [%s]" "$@"; printf "\n"; } >>"$ROUTE_LOG"' 'exit 0'
} >"$ROUTE_GIT"
chmod +x "${ROUTE_PY_DIR}/python3" "$ROUTE_GIT"

# Prints fast (native Git without Python), guard (policy engine ran) or none.
shim_route() {
	: >"$ROUTE_LOG"
	(cd "$REPO" && env -u GIT_DIR -u GIT_WORK_TREE -u GIT_COMMON_DIR \
		PATH="${ROUTE_PY_DIR}:${TEST_SYS_PATH}" AIDEVOPS_REAL_GIT_BIN="$ROUTE_GIT" \
		ROUTE_LOG="$ROUTE_LOG" "$@") </dev/null >/dev/null 2>&1
	if grep -qx 'python3' "$ROUTE_LOG"; then
		printf 'guard'
	elif grep -q '^git' "$ROUTE_LOG"; then
		printf 'fast'
	else
		printf 'none'
	fi
	return 0
}
assert_route() {
	local name="$1"
	local expected="$2"
	shift 2
	local route=""
	route=$(shim_route "$@")
	if [[ "$route" == "$expected" ]]; then
		pass "$name"
	else
		fail "$name (route=$route expected=$expected)"
	fi
	return 0
}

assert_route "fast path: status" fast "$SHIM" status --short
assert_route "fast path: -C rev-parse" fast "$SHIM" -C "$REPO" rev-parse HEAD
assert_route "fast path: --no-pager log" fast "$SHIM" --no-pager log -n 1
assert_route "fast path: neutral flags with -C diff" fast "$SHIM" --no-optional-locks -C "$REPO" --literal-pathspecs diff --stat
assert_route "fast path: --version" fast "$SHIM" --version
assert_route "fast path: -v" fast "$SHIM" -v
assert_route "fast path: repeated -C pairs then --version" fast "$SHIM" -C "$TEST_ROOT" -C repo --version
if [[ "$(shim_route "$SHIM" -C "$REPO" rev-parse HEAD)" == fast ]] &&
	[[ "$(<"$ROUTE_LOG")" == "git [-C] [${REPO}] [rev-parse] [HEAD]" ]]; then
	pass "fast path passes argv to native Git unchanged"
else
	fail "fast path passes argv to native Git unchanged (log=$(<"$ROUTE_LOG"))"
fi
for ROUTE_CASE in "checkout main" "commit -m x" "reset --hard" "branch -D feature/x" \
	"hash-object README.md" "reflog" "-c core.pager=cat status" "--config-env=core.pager=PAGER status" \
	"--git-dir=${REPO}/.git status" "--git-dir ${REPO}/.git status" "--work-tree ${REPO} status" \
	"--namespace other status" "-- status" "-C" "-C ${REPO}" "--exec-path status" "--bare status" \
	"--no-pager --version" "--version status" "-v -C ${REPO}" "-C ${REPO} -c x=y log"; do
	# shellcheck disable=SC2086 # Word splitting builds the argv; fixture paths contain no spaces.
	assert_route "guard path: git ${ROUTE_CASE}" guard "$SHIM" $ROUTE_CASE
done
assert_route "guard path: empty -C value" guard "$SHIM" -C "" status
assert_route "guard path: no arguments" guard "$SHIM"
assert_route "guard path: GIT_DIR override" guard GIT_DIR="${REPO}/.git" "$SHIM" status
assert_route "guard path: empty GIT_DIR override" guard GIT_DIR= "$SHIM" status
assert_route "guard path: GIT_WORK_TREE override" guard GIT_WORK_TREE="$REPO" "$SHIM" rev-parse HEAD
assert_route "guard path: GIT_COMMON_DIR override" guard GIT_COMMON_DIR="${REPO}/.git" "$SHIM" log

ROUTE_MISSED=""
while IFS= read -r ROUTE_SUBCOMMAND; do
	[[ "$(shim_route "$SHIM" "$ROUTE_SUBCOMMAND")" == fast ]] || ROUTE_MISSED="${ROUTE_MISSED} ${ROUTE_SUBCOMMAND}"
done < <(python3 -c 'import sys; sys.path.insert(0, sys.argv[1]); from canonical_git_policy import READ_ONLY; print("\n".join(sorted(READ_ONLY)))' "$SCRIPT_DIR")
if [[ -z "$ROUTE_MISSED" ]]; then
	pass "fast path covers every canonical_git_policy.READ_ONLY subcommand"
else
	fail "fast path covers every canonical_git_policy.READ_ONLY subcommand (missed:${ROUTE_MISSED})"
fi
if python3 - "$SCRIPT_DIR" "$SHIM" <<'PY'; then
import re
import sys

sys.path.insert(0, sys.argv[1])
from canonical_git_policy import READ_ONLY

text = open(sys.argv[2], encoding="utf-8").read()
body = re.search(r"^shim_is_read_only_subcommand\(\) \{\n(.*?)^\}", text, re.M | re.S)
assert body, "shim_is_read_only_subcommand not found"
arms = re.findall(r"^\s*([a-z][a-z| -]*)\)\s*return 0 ;;$", body.group(1), re.M)
shim = {name.strip() for arm in arms for name in arm.split("|")}
assert shim <= READ_ONLY, f"shim allows non-READ_ONLY subcommands: {sorted(shim - READ_ONLY)}"
assert shim == READ_ONLY, f"shim misses READ_ONLY subcommands: {sorted(READ_ONLY - shim)}"
PY
	pass "shim read-only allowlist equals canonical_git_policy.READ_ONLY"
else
	fail "shim read-only allowlist drifted from canonical_git_policy.READ_ONLY"
fi

# Fail-closed parity: a missing policy engine still blocks read-only commands.
: >"$ROUTE_LOG"
NO_PYTHON_RC=0
(cd "$REPO" && env PATH="$NO_PYTHON_DIR" AIDEVOPS_REAL_GIT_BIN="$ROUTE_GIT" ROUTE_LOG="$ROUTE_LOG" \
	"$NATIVE_BASH" "$SHIM" status) >/dev/null 2>&1 || NO_PYTHON_RC=$?
if [[ "$NO_PYTHON_RC" -eq 126 && ! -s "$ROUTE_LOG" ]]; then
	pass "read-only command still fails closed without python3"
else
	fail "read-only command still fails closed without python3 (rc=$NO_PYTHON_RC)"
fi
NO_GUARD_DIR="${TEST_ROOT}/no-guard-shim"
mkdir -p "$NO_GUARD_DIR"
cp "$SHIM" "${NO_GUARD_DIR}/git"
ln -s "${SCRIPT_DIR}/runtime-env.sh" "${NO_GUARD_DIR}/runtime-env.sh"
: >"$ROUTE_LOG"
NO_GUARD_RC=0
(cd "$REPO" && env PATH="${ROUTE_PY_DIR}:${TEST_SYS_PATH}" AIDEVOPS_REAL_GIT_BIN="$ROUTE_GIT" ROUTE_LOG="$ROUTE_LOG" \
	"${NO_GUARD_DIR}/git" status) >/dev/null 2>&1 || NO_GUARD_RC=$?
if [[ "$NO_GUARD_RC" -eq 126 && ! -s "$ROUTE_LOG" ]]; then
	pass "read-only command still fails closed without the guard script"
else
	fail "read-only command still fails closed without the guard script (rc=$NO_GUARD_RC)"
fi

# Verdict parity through the real policy engine for fall-through vectors.
shim_real_rc() {
	local rc=0
	(cd "$REPO" && env PATH="${SCRIPT_DIR}:${TEST_SYS_PATH}" "$SHIM" "$@") </dev/null >/dev/null 2>&1 || rc=$?
	printf '%s' "$rc"
	return 0
}
PARITY_STATUS_RC=$(shim_real_rc -c core.pager=cat status --short)
PARITY_VERSION_RC=$(shim_real_rc --no-pager --version)
PARITY_BRANCH_RC=$(shim_real_rc branch -D feature/example)
PARITY_DANGLING_RC=$(shim_real_rc -C)
if [[ "$PARITY_STATUS_RC" -eq 0 && "$PARITY_VERSION_RC" -eq 42 && "$PARITY_BRANCH_RC" -eq 42 && "$PARITY_DANGLING_RC" -eq 42 ]] &&
	git -C "$REPO" rev-parse --verify -q refs/heads/feature/example >/dev/null; then
	pass "fall-through vectors keep policy engine verdicts"
else
	fail "fall-through vectors keep policy engine verdicts (status=$PARITY_STATUS_RC version=$PARITY_VERSION_RC branch=$PARITY_BRANCH_RC dangling=$PARITY_DANGLING_RC)"
fi

# GH#41305: a timed-out probe is retried once with 4x the budget. A probe that
# times out twice still fails closed, and the budget floor (0.5 s) means the
# override cannot remove the wait.
SLOW_GIT="${TEST_ROOT}/slow-git"
printf '#!/usr/bin/env bash\nexec sleep 6\n' >"$SLOW_GIT"
chmod +x "$SLOW_GIT"
TIMEOUT_OUTPUT=$(env AIDEVOPS_CANONICAL_GIT_PROBE_TIMEOUT=0 python3 "$GUARD" --cwd "$REPO" --argv-json '["add","x"]' --real-git "$SLOW_GIT" 2>&1)
TIMEOUT_RC=$?
if [[ "$TIMEOUT_RC" -eq 42 && "$TIMEOUT_OUTPUT" == *"native Git repository probe timed out (git rev-parse in ${REPO}; waited 0.5s, then 2s)"* && "$TIMEOUT_OUTPUT" != *"Traceback"* ]]; then
	pass "native Git probe timeout fails closed after one retry, naming the probe"
else
	fail "native Git probe timeout is bounded (rc=$TIMEOUT_RC output=$TIMEOUT_OUTPUT)"
fi

# A probe that is slow only on its first attempt classifies from the retry:
# a non-canonical target is allowed and the canonical fixture stays blocked.
SLOW_FIRST_GIT="${TEST_ROOT}/slow-first-git"
SLOW_FIRST_MARKER="${TEST_ROOT}/slow-first-git.seen"
printf '#!/usr/bin/env bash\nif [[ ! -e %q ]]; then : >%q; exec sleep 6; fi\nexec %q "$@"\n' \
	"$SLOW_FIRST_MARKER" "$SLOW_FIRST_MARKER" "$NATIVE_GIT" >"$SLOW_FIRST_GIT"
chmod +x "$SLOW_FIRST_GIT"
# GH#41415: a plain scratch repo under a temp root is classified by path, so a
# git that never answers is not spawned and cannot block the command.
SCRATCH_RC=0
SCRATCH_OUTPUT=$(env AIDEVOPS_CANONICAL_GIT_PROBE_TIMEOUT=1 python3 "$GUARD" --cwd "$UNREGISTERED_REPO" --argv-json '["add","x"]' --real-git "$SLOW_GIT" 2>&1) || SCRATCH_RC=$?
if [[ "$SCRATCH_RC" -eq 0 ]]; then
	pass "plain temp scratch repo is allowed without a native probe"
else
	fail "plain temp scratch repo must skip the probe (rc=$SCRATCH_RC output=$SCRATCH_OUTPUT)"
fi
rm -f "$SLOW_FIRST_MARKER"
SLOW_FIRST_RC=0
SLOW_FIRST_OUTPUT=$(env AIDEVOPS_CANONICAL_GIT_PROBE_TIMEOUT=1 python3 "$GUARD" --cwd "$REPO" --argv-json '["add","x"]' --real-git "$SLOW_FIRST_GIT" 2>&1) || SLOW_FIRST_RC=$?
if [[ "$SLOW_FIRST_RC" -eq 42 && "$SLOW_FIRST_OUTPUT" == *"canonical worktree mutation via 'git add'"* ]]; then
	pass "slow first probe is retried and still blocks a canonical mutation"
else
	fail "slow first probe keeps canonical classification (rc=$SLOW_FIRST_RC output=$SLOW_FIRST_OUTPUT)"
fi

# Read-only subcommands are allowed in every repository, so they skip the probe.
READONLY_RC=0
python3 "$GUARD" --cwd "$REPO" --argv-json '["status"]' --real-git "$SLOW_GIT" >/dev/null 2>&1 || READONLY_RC=$?
if [[ "$READONLY_RC" -eq 0 ]]; then
	pass "read-only subcommand is allowed without a repository probe"
else
	fail "read-only subcommand skips the repository probe (rc=$READONLY_RC)"
fi

POSITIONAL_RC=0
python3 "$GUARD" --cwd "$REPO" --real-git "$NATIVE_GIT" -- status --short >/dev/null 2>&1 || POSITIONAL_RC=$?
if [[ "$POSITIONAL_RC" -eq 0 ]]; then
	pass "guard accepts positional argv after -- (allowed)"
else
	fail "guard accepts positional argv after -- (rc=$POSITIONAL_RC)"
fi
POSITIONAL_RC=0
python3 "$GUARD" --cwd "$REPO" --real-git "$NATIVE_GIT" -- switch --detach main >/dev/null 2>&1 || POSITIONAL_RC=$?
if [[ "$POSITIONAL_RC" -eq 42 ]]; then
	pass "guard blocks canonical mutation via positional argv"
else
	fail "guard blocks canonical mutation via positional argv (rc=$POSITIONAL_RC)"
fi

BARE_REPO="${TEST_ROOT}/bare-probe.git"
"$NATIVE_GIT" init -q --bare "$BARE_REPO"
NONREPO_DIR="${TEST_ROOT}/not-a-repo"
mkdir -p "$NONREPO_DIR"
BARE_RC=0
python3 "$GUARD" --cwd "$BARE_REPO" --real-git "$NATIVE_GIT" -- status >/dev/null 2>&1 || BARE_RC=$?
NONREPO_RC=0
python3 "$GUARD" --cwd "$NONREPO_DIR" --real-git "$NATIVE_GIT" -- status >/dev/null 2>&1 || NONREPO_RC=$?
if [[ "$BARE_RC" -eq 0 && "$NONREPO_RC" -eq 0 ]]; then
	pass "rev-parse fallback handles bare repo and non-repository cwd"
else
	fail "rev-parse fallback (bare rc=$BARE_RC non-repo rc=$NONREPO_RC)"
fi

LITERAL_REPO="${TEST_ROOT}/repo[1]"
mkdir -p "$LITERAL_REPO"
"$NATIVE_GIT" -C "$LITERAL_REPO" init -q -b main
if (cd "$LITERAL_REPO" && env PATH="${SHIM_BIN}:${TEST_SYS_PATH}" git status --short >/dev/null); then
	pass "shim accepts already-expanded literal metacharacter path"
else
	fail "shim accepts already-expanded literal metacharacter path"
fi

if python3 - "$SCRIPT_DIR" "$TEST_ROOT" "$NATIVE_GIT" "$OLD_BUNDLE" "$NEW_BUNDLE" "$NATIVE_BASH" <<'PY'; then
import os
import subprocess
import sys
from pathlib import Path

scripts, root, native, old, new, native_shell = sys.argv[1:]
sys.path.insert(0, scripts)
from native_git import NativeGitUnavailable, is_git_shim, real_git
from trusted_executable import trusted_executable

for key in ("AIDEVOPS_REAL_GIT_BIN", "AIDEVOPS_REAL_GIT"):
    os.environ.pop(key, None)
native_dir = Path(root) / "native"
native_dir.mkdir()
(native_dir / "git").symlink_to(native)
os.environ["PATH"] = os.pathsep.join((old, new, str(native_dir)))
assert is_git_shim(old + "/git") and is_git_shim(new + "/git")
assert real_git() == os.path.realpath(native)
for override in (old + "/git", "git", root, root + "/missing"):
    os.environ["AIDEVOPS_REAL_GIT_BIN"] = override
    try:
        real_git()
    except NativeGitUnavailable as error:
        assert str(error).startswith("BLOCKED:")
    else:
        raise AssertionError("invalid override accepted")
os.environ.pop("AIDEVOPS_REAL_GIT_BIN")
os.environ["PATH"] = old + os.pathsep + new
try:
    real_git()
except NativeGitUnavailable:
    pass
else:
    raise AssertionError("all-shim PATH accepted")

# Invoke the captured native shell, not the constrained PATH or shim directory.
assert Path(native_shell).is_absolute() and Path(native_shell).is_file()
environment = {**os.environ, "PATH": os.defpath, "AIDEVOPS_RUNTIME_ENV_LIBRARY_ONLY": "1"}
shell = [native_shell, "-uc", 'source "$1/runtime-env.sh"; aidevops_resolve_trusted_tool "$2" "$3"', "_", scripts]
# Trusted Git lookup must also work without a Python interpreter on PATH.
for path in (os.defpath, str(native_dir)):
    for name, search in (("git", os.defpath), ("git", str(native_dir)), ("git", ""), ("../git", os.defpath), (".", os.defpath), ("..", os.defpath)):
        expected = trusted_executable(name, search)
        result = subprocess.run([*shell, name, search], env={**environment, "PATH": path}, text=True, capture_output=True)
        assert (result.stdout.strip() if result.returncode == 0 else None) == expected, (path, name, search, result.stderr)
assert trusted_executable("git", str(native_dir)) is None
assert subprocess.run([sys.executable, "-I", "-S", "-B", scripts + "/trusted_executable.py", "../git"], env=environment).returncode == 2
PY
	pass "native resolver rejects overrides and all shims; shell trust matches Python"
else
	fail "shared native Git and trusted-tool regression checks"
fi

if bash -c '
	before="$PATH"
	AIDEVOPS_RUNTIME_ENV_LIBRARY_ONLY=1 source "$1/runtime-env.sh" || exit 1
	[[ "$PATH" == "$before" ]] || exit 1
	[[ "$(AIDEVOPS_PATH_KEEP_MISSING=1 aidevops_compose_path /example/ /example/// /)" == /example:/ ]] || exit 1
	! aidevops_physical_path "" || exit 1
	HOME="$2/missing-home" aidevops_service_path "" | command -p grep -F "$2/missing-home/.bun/bin" >/dev/null || exit 1
	AIDEVOPS_REAL_GIT_BIN="$1/git" aidevops_resolve_native_git && exit 1
	AIDEVOPS_REAL_GIT_BIN=relative aidevops_resolve_native_git && exit 1
	exit 0
' _ "$SCRIPT_DIR" "$TEST_ROOT"; then
	pass "runtime library mode, slash deduplication, stable dirs and invalid overrides"
else
	fail "runtime path and override regression checks"
fi
bash "${SCRIPT_DIR}/runtime-env.sh" >/dev/null 2>&1
if [[ "$?" -eq 2 ]]; then
	pass "runtime library rejects direct execution"
else
	fail "runtime library rejects direct execution"
fi

# GH#41602: a command is judged by the repository it acts on, not by the caller's cwd.
assert_blocked_reason() {
	local name="$1"
	local cwd="$2"
	local command="$3"
	local expected="$4"
	local output=""
	output=$(python3 "$GUARD" --cwd "$cwd" --command "$command" 2>&1)
	local rc=$?
	if [[ "$rc" -eq 42 && "$output" == *"BLOCKED by canonical Git guard: "*"$expected"* ]]; then
		pass "$name"
	else
		fail "$name (rc=$rc output=$output)"
	fi
	return 0
}

INIT_ROOT="${TEST_ROOT}/init-targets"
mkdir -p "$INIT_ROOT" "${INIT_ROOT}/empty"
REPO_REAL=$(cd "$REPO" && pwd -P)
assert_allowed "init into an absent path outside any repository from a canonical cwd" "$REPO" "git init -q '${INIT_ROOT}/fresh'"
assert_allowed "init with branch option into an empty directory from a canonical cwd" "$REPO" "git init -q -b main '${INIT_ROOT}/empty'"
assert_allowed "init resolves -C before its relative destination" "$REPO" "git -C '$INIT_ROOT' init -q relative"
assert_allowed "init accepts a bare destination with an initial branch" "$REPO" "git init --bare -q --initial-branch=main '${INIT_ROOT}/bare.git'"
# GH#41733: `-c` never moves init's destination; keys that source content stay refused.
assert_allowed "init accepts a global config option" "$REPO" "git -c init.defaultBranch=main init -q '${INIT_ROOT}/cfg'"
mkdir -p "${INIT_ROOT}/archive-scratch"
ARCHIVE_INIT_RC=0
python3 "$GUARD" --cwd "$REPO" --real-git "$NATIVE_GIT" -- -c core.hooksPath=/dev/null -c diff.autoRefreshIndex=false -C "${INIT_ROOT}/archive-scratch" init --bare --quiet --object-format=sha1 >/dev/null 2>&1 || ARCHIVE_INIT_RC=$?
if [[ "$ARCHIVE_INIT_RC" -eq 0 ]]; then
	pass "init accepts the worktree-archive -c/-C scratch argv"
else
	fail "init accepts the worktree-archive -c/-C scratch argv (rc=$ARCHIVE_INIT_RC)"
fi
assert_blocked_reason "init with a -c template directory is refused" "$INIT_ROOT" "git -c init.templateDir='${REPO}/tpl' init -q '${INIT_ROOT}/cfg-tpl'" "config 'init.templateDir' can change what 'git init' writes"
assert_blocked_reason "init with a -c include is refused" "$INIT_ROOT" "git -c include.path='${INIT_ROOT}/extra.cfg' init -q '${INIT_ROOT}/cfg-include'" "config 'include.path' can change"
assert_blocked_reason "init with a mixed-case -c includeIf is refused" "$INIT_ROOT" "git -c IncludeIf.onbranch:main.path=x init -q '${INIT_ROOT}/cfg-includeif'" "can change what 'git init' writes"
assert_blocked_reason "init with an unresolved shell -c entry is refused" "$INIT_ROOT" "git -c \"\$KEY\"=x init -q '${INIT_ROOT}/cfg-shell'" "unresolved shell syntax"
# GH#41764: the parser joins backslash-newline continuations as bash does, so
# the joined key and destination are classified, not treated as unresolved.
assert_blocked_reason "init with a line-continued -c template key is refused" "$INIT_ROOT" "git -c init.templa"$'\\\n'"teDir='${INIT_ROOT}/tpl' init -q '${INIT_ROOT}/cfg-cont'" "config 'init.templateDir' can change what 'git init' writes"
assert_blocked_reason "init with a line-continued canonical destination is refused" "$INIT_ROOT" "git init -q '${REPO}'"$'\\\n' "canonical worktree mutation via 'git init'"
assert_blocked_reason "init with -c and -C into canonical stays blocked" "$INIT_ROOT" "git -c core.hooksPath=/dev/null -C '$REPO' init -q nested" "canonical worktree mutation via 'git init'"
assert_allowed "init without destination in a non-repository cwd" "$INIT_ROOT" "git init -q"
assert_blocked_reason "init without destination in a canonical cwd stays blocked and names it" "$REPO" "git init -q" "canonical worktree mutation via 'git init' targeting ${REPO_REAL}"
assert_blocked_reason "init of the canonical path is blocked from outside it" "$INIT_ROOT" "git init '$REPO'" "targeting ${REPO_REAL}"
assert_blocked_reason "init below the canonical checkout is blocked from outside it" "$INIT_ROOT" "git init '${REPO}/nested'" "canonical worktree mutation via 'git init'"
assert_blocked "init via a relative path into canonical is blocked from outside it" "git init ../repo/nested" "$INIT_ROOT"
assert_blocked "init via a symlink alias of canonical is blocked" "git init '${TEST_ROOT}/canonical-alias/nested'" "$INIT_ROOT"
assert_blocked "init -C into canonical is blocked from outside it" "git -C '$REPO' init -q nested" "$INIT_ROOT"
assert_blocked "init -C into a canonical subdirectory is blocked" "git -C '$REPO' init -q" "$INIT_ROOT"
assert_blocked "init separate git dir inside canonical is blocked" "git init -q --separate-git-dir '${REPO}/sep.git' '${INIT_ROOT}/sep-work'" "$REPO"
assert_blocked "init with a registered separate repository is blocked" "git init '$SEPARATE_REPO'" "$INIT_ROOT"
assert_blocked "init template inside canonical is blocked" "git init --template '${REPO}/tpl' '${INIT_ROOT}/tpl-work'" "$REPO"
assert_blocked_reason "init with an unknown option is unresolvable" "$REPO" "git init --mystery '${INIT_ROOT}/mystery'" "unresolvable Git repository target for 'git init'"
assert_blocked_reason "init with two destinations is unresolvable" "$REPO" "git init '${INIT_ROOT}/one' '${INIT_ROOT}/two'" "unresolvable Git repository target for 'git init'"
assert_blocked_reason "init with a repository redirect is unresolvable" "$REPO" "git --git-dir='${INIT_ROOT}/redir.git' init -q" "unresolvable Git repository target for 'git init'"
assert_blocked_reason "init with a work-tree redirect is unresolvable" "$REPO" "git --work-tree '${INIT_ROOT}/wt' init -q '${INIT_ROOT}/wt-repo'" "unresolvable Git repository target for 'git init'"
assert_blocked_reason "init with an unresolved shell destination is unresolvable" "$INIT_ROOT" "git init \"\$DEST\"" "unresolved shell syntax"
# GH#42167: bundled short flags (-qb/-qbx/-bq) and -C to a new outside directory are safe;
# unknown bundled letters, missing -b values, regular-file -C, and canonical-subdir -C stay blocked.
assert_allowed "init with bundled -qb and branch name outside canonical is allowed (GH#42167)" "$REPO" "git init -qb main '${INIT_ROOT}/bundled-qb'"
assert_allowed "init with attached -qbx branch name outside canonical is allowed (GH#42167)" "$REPO" "git init -qbmain '${INIT_ROOT}/bundled-qbx'"
assert_allowed "init with attached -bq branch name outside canonical is allowed (GH#42167)" "$REPO" "git init -bq '${INIT_ROOT}/bundled-bq'"
assert_blocked_reason "init with unknown bundled short option -qx stays unresolvable (GH#42167)" "$REPO" "git init -qx '${INIT_ROOT}/bundled-qx'" "unsupported option '-qx'"
assert_blocked_reason "init with bundled -qb missing branch value stays unresolvable (GH#42167)" "$REPO" "git init -qb" "option '-b' has no value"
assert_allowed "init with a not-yet-created -C directory outside canonical is allowed (GH#42167)" "$REPO" "git -C '${INIT_ROOT}/does-not-exist' init -qb main"
assert_blocked_reason "init with a not-yet-created -C directory inside canonical stays blocked (GH#42167)" "$INIT_ROOT" "git -C '${REPO}/does-not-exist' init -qb main" "canonical worktree mutation via 'git init'"
printf 'not a dir\n' >"${INIT_ROOT}/regular-file"
assert_blocked_reason "init with a regular-file -C target stays unresolvable (GH#42167)" "$REPO" "git -C '${INIT_ROOT}/regular-file' init -q" "the '-C' path is not a directory"
assert_blocked_reason "a dangling -C option is unresolvable" "$REPO" "git -C" "unresolvable Git repository target: option '-C' has no value"
assert_blocked_reason "missing -C directory is unresolvable for any mutation" "$INIT_ROOT" "git -C '${INIT_ROOT}/does-not-exist' commit -m x" "unresolvable Git repository target: the '-C' path"
assert_blocked_reason "-C into canonical from outside is blocked and names the target" "$INIT_ROOT" "git -C '$REPO' commit -m x" "canonical worktree mutation via 'git commit' in ${REPO_REAL}"
assert_blocked_reason "a bare commit in a canonical cwd stays blocked and names the target" "$REPO" "git commit -m x" "canonical worktree mutation via 'git commit' in ${REPO_REAL}"
mkdir -p "${INIT_ROOT}/symlinked-dot-git"
ln -s "${REPO}/.git" "${INIT_ROOT}/symlinked-dot-git/.git"
assert_blocked_reason "init through a symlinked .git is unresolvable" "$REPO" "git init -q '${INIT_ROOT}/symlinked-dot-git'" "the destination's '.git' is a link or gitfile"
if [[ -f "${LINKED}/.git" ]]; then
	assert_blocked_reason "init --separate-git-dir into a linked worktree of canonical is blocked" "$REPO" "git init -q --separate-git-dir '${INIT_ROOT}/moved.git' '$LINKED'" "the destination's '.git' is a link or gitfile"
	assert_blocked_reason "init --shared into a linked worktree of canonical is blocked" "$REPO" "git init -q --shared=all '$LINKED'" "the destination's '.git' is a link or gitfile"
else
	fail "linked worktree fixture is available for init regression cases"
fi
assert_blocked_reason "a refused -C into Git metadata names the metadata, not the caller" "$INIT_ROOT" "git -C '${REPO}/.git' config user.name x" "canonical worktree mutation via 'git config' in ${REPO_REAL}/.git"
INIT_SHIM_RC=0
(cd "$REPO" && env PATH="${SHIM_BIN}:${TEST_SYS_PATH}" git init -q "${INIT_ROOT}/via-shim") >/dev/null 2>&1 || INIT_SHIM_RC=$?
if [[ "$INIT_SHIM_RC" -eq 0 && -d "${INIT_ROOT}/via-shim/.git" ]]; then
	pass "shim creates a repository outside canonical while standing in a canonical checkout"
else
	fail "shim init outside canonical from a canonical cwd (rc=$INIT_SHIM_RC)"
fi
INIT_SHIM_RC=0
(cd "$INIT_ROOT" && env PATH="${SHIM_BIN}:${TEST_SYS_PATH}" git -C "$REPO" commit --allow-empty -q -m blocked) >/dev/null 2>&1 || INIT_SHIM_RC=$?
if [[ "$INIT_SHIM_RC" -eq 42 && "$(git -C "$REPO" rev-parse HEAD)" == "$INITIAL_HEAD" ]]; then
	pass "shim still refuses -C into canonical from outside and leaves HEAD unchanged"
else
	fail "shim -C into canonical from outside (rc=$INIT_SHIM_RC)"
fi

# GH#41749: npm prefixes every Git call with --no-replace-objects. Its unresolved
# git-dependency path mirrors into cwd/.git, then runs `init` and `checkout` there.
mkdir -p "${INIT_ROOT}/npm-neutral"
assert_allowed "init accepts npm's target-neutral --no-replace-objects flag" "${INIT_ROOT}/npm-neutral" "git --no-replace-objects init"
assert_blocked_reason "a neutral flag does not open init into canonical" "$INIT_ROOT" "git --no-replace-objects -C '$REPO' init -q nested" "canonical worktree mutation via 'git init'"
assert_blocked_reason "a global --bare stays unsupported for init" "$INIT_ROOT" "git --bare init -q '${INIT_ROOT}/global-bare'" "only '-C' and '-c' global options are supported"
NPM_CLONE_TARGET="${INIT_ROOT}/git-clone-npm"
mkdir -p "$NPM_CLONE_TARGET"
NPM_CLONE_RC=0
(
	cd "$NPM_CLONE_TARGET" &&
		env PATH="${SHIM_BIN}:${TEST_SYS_PATH}" git --no-replace-objects clone --mirror -q "$REPO" "${NPM_CLONE_TARGET}/.git" &&
		env PATH="${SHIM_BIN}:${TEST_SYS_PATH}" git --no-replace-objects init -q &&
		env PATH="${SHIM_BIN}:${TEST_SYS_PATH}" git --no-replace-objects checkout -q "$INITIAL_HEAD"
) >/dev/null 2>&1 || NPM_CLONE_RC=$?
if [[ "$NPM_CLONE_RC" -eq 0 && "$(git -C "$NPM_CLONE_TARGET" rev-parse HEAD)" == "$INITIAL_HEAD" ]]; then
	pass "shim replays npm's mirror-clone, init and checkout in an empty non-repository cwd"
else
	fail "shim replays npm's mirror-clone, init and checkout in an empty non-repository cwd (rc=$NPM_CLONE_RC)"
fi

# GH#41755: a null-device config file only removes configuration; any other
# config file still refuses, and a canonical destination stays refused.
shim_env_rc() {
	local cwd="$1"
	shift
	local rc=0
	(cd "$cwd" && env PATH="${SHIM_BIN}:${TEST_SYS_PATH}" "$@") >/dev/null 2>&1 || rc=$?
	printf '%s\n' "$rc"
	return 0
}
# GH#41744: path redirect variables are init targets, not blanket refusals.
mkdir -p "${INIT_ROOT}/envtmp"
shim_init_env_case() {
	local name="$1"
	local expect="$2"
	shift 2
	local rc
	rc=$(shim_env_rc "$INIT_ROOT" "$@")
	if [[ "$expect" == allow && "$rc" -eq 0 ]] || [[ "$expect" == refuse && "$rc" -eq 42 ]]; then
		pass "$name"
	else
		fail "$name (rc=$rc)"
	fi
	return 0
}
shim_init_env_case "shim init accepts GIT_DIR/GIT_WORK_TREE into a fresh temp directory" allow \
	"GIT_DIR=${INIT_ROOT}/envtmp/.git" "GIT_WORK_TREE=${INIT_ROOT}/envtmp" git init -q
mkdir -p "${INIT_ROOT}/linktpl"
ln -sfn "${REPO}/.git/config" "${INIT_ROOT}/linktpl/config"
shim_init_env_case "shim init refuses a GIT_TEMPLATE_DIR holding a symlink" refuse \
	"GIT_TEMPLATE_DIR=${INIT_ROOT}/linktpl" git init -q --bare "${INIT_ROOT}/env-tpl"
shim_init_env_case "shim init refuses a --template holding a symlink" refuse \
	git init -q --bare "--template=${INIT_ROOT}/linktpl" "${INIT_ROOT}/env-tpl2"
mkdir -p "${INIT_ROOT}/cfg-gd"
ln -sfn "${REPO}/.git/config" "${INIT_ROOT}/cfg-gd/config"
shim_init_env_case "shim init refuses a GIT_DIR whose config is a symlink" refuse \
	"GIT_DIR=${INIT_ROOT}/cfg-gd" "GIT_WORK_TREE=${INIT_ROOT}/envtmp" git init -q --shared=all
mkdir -p "${INIT_ROOT}/cd-gd"
printf '%s\n' "${REPO}/.git" >"${INIT_ROOT}/cd-gd/commondir"
shim_init_env_case "shim init refuses a GIT_DIR whose commondir is canonical" refuse \
	"GIT_DIR=${INIT_ROOT}/cd-gd" "GIT_WORK_TREE=${INIT_ROOT}/envtmp" git init -q
# GH#41744: a commondir target is itself a Git directory init writes into, so its
# control entries (for example a symlinked config) must be screened too.
mkdir -p "${INIT_ROOT}/nested-common" "${INIT_ROOT}/nested-gd"
ln -sfn "${REPO}/.git/config" "${INIT_ROOT}/nested-common/config"
printf '%s\n' "${INIT_ROOT}/nested-common" >"${INIT_ROOT}/nested-gd/commondir"
shim_init_env_case "shim init refuses a commondir target with a symlinked config" refuse \
	"GIT_DIR=${INIT_ROOT}/nested-gd" "GIT_WORK_TREE=${INIT_ROOT}/envtmp" git init -q --shared=all
# GH#41744: a normal init writes to <destination>/.git, so worktree entries such
# as a user `config` symlink must not be treated as Git metadata.
mkdir -p "${INIT_ROOT}/worktree-symlink"
ln -sfn "${INIT_ROOT}/user-config" "${INIT_ROOT}/worktree-symlink/config"
shim_init_env_case "shim init accepts a worktree root config symlink" allow \
	git init -q "${INIT_ROOT}/worktree-symlink"
mkdir -p "${INIT_ROOT}/bare-symlink"
ln -sfn "${REPO}/.git/config" "${INIT_ROOT}/bare-symlink/config"
shim_init_env_case "shim init refuses a bare destination holding a symlinked config" refuse \
	git init -q --bare "${INIT_ROOT}/bare-symlink"
shim_init_env_case "shim init refuses GIT_DIR inside a canonical checkout" refuse \
	"GIT_DIR=${REPO}/.git" git init -q "${INIT_ROOT}/env-gd"
shim_init_env_case "shim init refuses GIT_WORK_TREE inside a canonical checkout" refuse \
	"GIT_WORK_TREE=${REPO}" git init -q "${INIT_ROOT}/env-wt"
shim_init_env_case "shim init refuses GIT_INDEX_FILE inside a canonical checkout" refuse \
	"GIT_INDEX_FILE=${REPO}/.git/index" git init -q "${INIT_ROOT}/env-ix"
shim_init_env_case "shim init refuses GIT_CONFIG_COUNT with a template key" refuse \
	GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=init.templateDir "GIT_CONFIG_VALUE_0=${REPO}/tpl" git init -q "${INIT_ROOT}/env-cfg"
mkdir -p "${INIT_ROOT}/null-tpl" "${INIT_ROOT}/null-global"
INIT_SHIM_RC=$(shim_env_rc "${INIT_ROOT}/null-global" GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1 git init --quiet "--template=${INIT_ROOT}/null-tpl")
if [[ "$INIT_SHIM_RC" -eq 0 && -d "${INIT_ROOT}/null-global/.git" ]]; then
	pass "shim init accepts the model-replay GIT_CONFIG_GLOBAL=/dev/null sandbox"
else
	fail "shim init accepts the model-replay GIT_CONFIG_GLOBAL=/dev/null sandbox (rc=$INIT_SHIM_RC)"
fi
INIT_SHIM_RC=$(shim_env_rc "$INIT_ROOT" GIT_CONFIG_SYSTEM=/dev/null git init -q "${INIT_ROOT}/null-system")
if [[ "$INIT_SHIM_RC" -eq 0 && -d "${INIT_ROOT}/null-system/.git" ]]; then
	pass "shim init accepts GIT_CONFIG_SYSTEM=/dev/null"
else
	fail "shim init accepts GIT_CONFIG_SYSTEM=/dev/null (rc=$INIT_SHIM_RC)"
fi
INIT_SHIM_RC=$(shim_env_rc "$INIT_ROOT" "GIT_CONFIG_GLOBAL=${TEST_ROOT}/config" git init -q "${INIT_ROOT}/file-global")
if [[ "$INIT_SHIM_RC" -eq 42 && ! -e "${INIT_ROOT}/file-global" ]]; then
	pass "shim init still refuses a GIT_CONFIG_GLOBAL file"
else
	fail "shim init still refuses a GIT_CONFIG_GLOBAL file (rc=$INIT_SHIM_RC)"
fi
INIT_SHIM_RC=$(shim_env_rc "$INIT_ROOT" GIT_CONFIG_GLOBAL=/dev/null git init -q "${REPO}/null-nested")
if [[ "$INIT_SHIM_RC" -eq 42 && ! -e "${REPO}/null-nested" ]]; then
	pass "shim init with GIT_CONFIG_GLOBAL=/dev/null still refuses a canonical destination"
else
	fail "shim init with GIT_CONFIG_GLOBAL=/dev/null still refuses a canonical destination (rc=$INIT_SHIM_RC)"
fi
printf '\357\273\277[include]\n\tpath = /nonexistent/extra.conf\n' >"${INIT_ROOT}/bom.conf"
INIT_SHIM_RC=$(shim_env_rc "$INIT_ROOT" "GIT_CONFIG_GLOBAL=${INIT_ROOT}/bom.conf" git init -q "${INIT_ROOT}/bom-global")
if [[ "$INIT_SHIM_RC" -eq 42 && ! -e "${INIT_ROOT}/bom-global" ]]; then
	pass "shim init refuses a BOM-prefixed [include] config file"
else
	fail "shim init refuses a BOM-prefixed [include] config file (rc=$INIT_SHIM_RC)"
fi
printf '[user]\n\tname = x\n' >"${INIT_ROOT}/rel.conf"
INIT_SHIM_RC=$(shim_env_rc "$INIT_ROOT" "GIT_CONFIG_GLOBAL=rel.conf" git init -q "${INIT_ROOT}/rel-global")
if [[ "$INIT_SHIM_RC" -eq 42 && ! -e "${INIT_ROOT}/rel-global" ]]; then
	pass "shim init refuses a relative GIT_CONFIG_GLOBAL path"
else
	fail "shim init refuses a relative GIT_CONFIG_GLOBAL path (rc=$INIT_SHIM_RC)"
fi

printf '\nTests: %d, Failures: %d\n' "$TESTS" "$FAILURES"
[[ "$FAILURES" -eq 0 ]]
