#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
#
# test-privacy-guard.sh — Smoke tests for the privacy guard pre-push hook.
#
# These tests DO NOT call gh or hit the network. They stub the privacy
# library's "is public" function by overriding PRIVACY_REPOS_CONFIG and
# sourcing the library directly, bypassing the gh probe.
#
# Tests:
#   1. Match blocks: TODO.md diff introducing a private slug → scanner returns 1
#   2. Sanitised passes: TODO.md diff without private slug → scanner returns 0
#   3. Source/code diffs are scanned too: diff in src/ → scanner returns 1 on leak
#   4. Extra-slug file: privacy-guard-extra-slugs.txt entries are picked up
#   5. Enumerate: repos.json with mirror_upstream / local_only → enumerated correctly
#
# Usage:
#   .agents/scripts/test-privacy-guard.sh
# Exit code 0 = all tests pass, 1 = at least one failure.

set -u

# Colours
if [[ -t 1 ]]; then
	GREEN=$'\033[0;32m'
	RED=$'\033[0;31m'
	BLUE=$'\033[0;34m'
	NC=$'\033[0m'
else
	GREEN="" RED="" BLUE="" NC=""
fi

TESTS_RUN=0
TESTS_FAILED=0

pass() {
	TESTS_RUN=$((TESTS_RUN + 1))
	printf '  %sPASS%s %s\n' "$GREEN" "$NC" "$1"
	return 0
}

fail() {
	TESTS_RUN=$((TESTS_RUN + 1))
	TESTS_FAILED=$((TESTS_FAILED + 1))
	printf '  %sFAIL%s %s\n' "$RED" "$NC" "$1"
	return 0
}

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
HELPER="${SCRIPT_DIR}/privacy-guard-helper.sh"

if [[ ! -f "$HELPER" ]]; then
	printf 'test harness cannot find helper at %s\n' "$HELPER" >&2
	exit 1
fi

# Set up a temp scratch area with a fake repos.json and a fake git repo
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT

export PRIVACY_REPOS_CONFIG="${TMP}/repos.json"
export PRIVACY_CACHE_FILE="${TMP}/cache.json"

cat >"$PRIVACY_REPOS_CONFIG" <<'EOF'
{
  "initialized_repos": [
    {
      "slug": "testorg/public-repo",
      "path": "/tmp/public-repo",
      "pulse": true
    },
    {
      "slug": "testorg/private-mirror",
      "path": "/tmp/private-mirror",
      "pulse": false,
      "mirror_upstream": "upstream/source-repo"
    },
    {
      "slug": "testorg/local-only",
      "path": "/tmp/local-only",
      "local_only": true
    }
  ]
}
EOF

# shellcheck source=privacy-guard-helper.sh
source "$HELPER"

printf '%sRunning privacy-guard tests%s\n' "$BLUE" "$NC"

# -----------------------------------------------------------------------------
# Test 5: enumerate
# -----------------------------------------------------------------------------
# Known-public visibility keeps a pulse-enabled repo out of the list
# (unknown visibility on pulse-enabled repos fails closed).
printf '{"testorg/public-repo": {"private": false, "checked_at": %s}}\n' "$(date +%s)" >"$PRIVACY_CACHE_FILE"
slugs=$(privacy_enumerate_private_slugs 2>/dev/null)
rm -f "$PRIVACY_CACHE_FILE"
if printf '%s\n' "$slugs" | grep -q '^testorg/private-mirror$' &&
	printf '%s\n' "$slugs" | grep -q '^testorg/local-only$'; then
	pass "enumerate picks up mirror_upstream and local_only entries"
else
	fail "enumerate missed expected slugs. Output:"
	printf '%s\n' "$slugs" | sed 's/^/     /'
fi

if printf '%s\n' "$slugs" | grep -q '^testorg/public-repo$'; then
	fail "enumerate incorrectly included public testorg slug"
else
	pass "enumerate excludes non-private testorg/public-repo slug"
fi

# Expired public entries must not suppress the pulse-enabled fallback. Private
# cache entries remain protected regardless of age (including non-pulse repos).
for cache_entry in \
	'{"private":false,"checked_at":1}' \
	'{"private":false}' \
	'{"private":true,"checked_at":1}'; do
	printf '{"testorg/public-repo":%s}\n' "$cache_entry" >"$PRIVACY_CACHE_FILE"
	slugs=$(privacy_enumerate_private_slugs 2>/dev/null)
	if printf '%s\n' "$slugs" | grep -q '^testorg/public-repo$'; then
		pass "enumerate protects pulse repo with stale visibility: $cache_entry"
	else
		fail "enumerate missed pulse repo with stale visibility: $cache_entry"
	fi
done

# A public observation older than the 10-minute push-probe TTL but inside the
# enumeration window stays known-public: enumeration never refreshes the cache,
# so expiring it at PRIVACY_CACHE_TTL turned every public pulse repo private.
printf '{"testorg/public-repo":{"private":false,"checked_at":%s}}\n' "$(($(date +%s) - 3600))" >"$PRIVACY_CACHE_FILE"
slugs=$(PRIVACY_ENUM_PUBLIC_TTL=604800 privacy_enumerate_private_slugs 2>/dev/null)
if printf '%s\n' "$slugs" | grep -q '^testorg/public-repo$'; then
	fail "enumerate treated a 1-hour-old public observation as private"
else
	pass "enumerate keeps a 1-hour-old public observation known-public"
fi
printf '{"testorg/public-repo":{"private":false,"checked_at":%s}}\n' "$(($(date +%s) - 8 * 86400))" >"$PRIVACY_CACHE_FILE"
slugs=$(PRIVACY_ENUM_PUBLIC_TTL=604800 privacy_enumerate_private_slugs 2>/dev/null)
if printf '%s\n' "$slugs" | grep -q '^testorg/public-repo$'; then
	pass "enumerate fails closed on an 8-day-old public observation"
else
	fail "enumerate trusted a public observation beyond PRIVACY_ENUM_PUBLIC_TTL"
fi

# A non-numeric TTL must not make jq drop the whole cached-visibility class.
printf '{"testorg/public-repo":{"private":true,"checked_at":%s}}\n' "$(date +%s)" >"$PRIVACY_CACHE_FILE"
slugs=$(PRIVACY_ENUM_PUBLIC_TTL=7d privacy_enumerate_private_slugs 2>/dev/null)
if printf '%s\n' "$slugs" | grep -q '^testorg/public-repo$'; then
	pass "enumerate keeps cached-private coverage with an invalid TTL"
else
	fail "invalid PRIVACY_ENUM_PUBLIC_TTL dropped cached-private slugs"
fi

# An explicit repos.json private flag wins over a fresh public cache entry.
printf '{"testorg/public-repo":{"private":false,"checked_at":%s}}\n' "$(date +%s)" >"$PRIVACY_CACHE_FILE"
printf '{"initialized_repos":[{"slug":"testorg/public-repo","private":true,"pulse":false}]}\n' >"${TMP}/explicit-private.json"
slugs=$(PRIVACY_REPOS_CONFIG="${TMP}/explicit-private.json" privacy_enumerate_private_slugs 2>/dev/null)
if printf '%s\n' "$slugs" | grep -q '^testorg/public-repo$'; then
	pass "enumerate honours explicit private:true despite a public cache entry"
else
	fail "fresh public cache entry overrode explicit private:true"
fi

printf '{"testorg/public-repo":{"private":true,"checked_at":1}}\n' >"$PRIVACY_CACHE_FILE"
printf '{"initialized_repos":[{"slug":"testorg/public-repo","pulse":false}]}\n' >"${TMP}/nonpulse.json"
slugs=$(PRIVACY_REPOS_CONFIG="${TMP}/nonpulse.json" privacy_enumerate_private_slugs 2>/dev/null)
if printf '%s\n' "$slugs" | grep -q '^testorg/public-repo$'; then
	pass "enumerate retains expired private entries for non-pulse repos"
else
	fail "enumerate dropped expired private entry for non-pulse repo"
fi
rm -f "$PRIVACY_CACHE_FILE"

# -----------------------------------------------------------------------------
# Test 4: extra slug file
# -----------------------------------------------------------------------------
EXTRA_DIR="${TMP}/configs"
mkdir -p "$EXTRA_DIR"
EXTRA_FILE="${EXTRA_DIR}/privacy-guard-extra-slugs.txt"
cat >"$EXTRA_FILE" <<'EOF'
# extra private slugs
testorg/extra-secret-repo
EOF

# Override HOME temporarily so the helper reads our test extra-slugs file
ORIG_HOME="$HOME"
export HOME="$TMP"
mkdir -p "$HOME/.aidevops/configs"
cp "$EXTRA_FILE" "$HOME/.aidevops/configs/privacy-guard-extra-slugs.txt"
slugs_with_extra=$(privacy_enumerate_private_slugs 2>/dev/null)
export HOME="$ORIG_HOME"

if printf '%s\n' "$slugs_with_extra" | grep -q '^testorg/extra-secret-repo$'; then
	pass "enumerate includes entries from privacy-guard-extra-slugs.txt"
else
	fail "enumerate missed extra slug from config file. Output:"
	printf '%s\n' "$slugs_with_extra" | sed 's/^/     /'
fi

# -----------------------------------------------------------------------------
# Prepare a real git repo for diff scanning tests
# -----------------------------------------------------------------------------
REPO="${TMP}/fake-repo"
mkdir -p "$REPO"
(
	cd "$REPO" || exit 1
	git init --quiet
	git config user.email 'test@example.com'
	git config user.name 'Test'
	git config commit.gpgsign false
	# Initial empty commit
	git commit --allow-empty -m 'init' --quiet
) || {
	printf 'failed to create fake repo\n' >&2
	exit 1
}

SLUGS_FILE="${TMP}/private-slugs.txt"
cat >"$SLUGS_FILE" <<'EOF'
testorg/private-mirror
testorg/local-only
EOF

# -----------------------------------------------------------------------------
# Test 1: TODO.md diff with private slug → blocks
# -----------------------------------------------------------------------------
(
	cd "$REPO" || exit 1
	cat >TODO.md <<'EOF'
- [x] r005 Sync mirror testorg/private-mirror run:custom/scripts/mirror-sync.sh
EOF
	git add TODO.md
	git commit -m 'add TODO with private slug' --quiet
) || fail "could not seed test 1 repo state"

# Scan the newly added commit against the initial empty commit
base=$(git -C "$REPO" rev-list --max-parents=0 HEAD)
head=$(git -C "$REPO" rev-parse HEAD)

pushd "$REPO" >/dev/null || exit 1
hits=$(privacy_scan_diff "$base" "$head" "$SLUGS_FILE")
rc=$?
popd >/dev/null || exit 1
if [[ "$rc" -eq 1 ]] && printf '%s' "$hits" | grep -q 'testorg/private-mirror'; then
	pass "diff with private slug in TODO.md is flagged"
else
	fail "diff with private slug not flagged (rc=$rc hits=$hits)"
fi

# The public push fast path must retain lines containing only a basename.
(
	cd "$REPO" || exit 1
	printf '%s\n' 'gettext_private-mirror' >README.md
	git add README.md
	git commit -m 'add private basename' --quiet
) || fail "could not seed basename diff"
base=$(git -C "$REPO" rev-parse HEAD~1)
head=$(git -C "$REPO" rev-parse HEAD)
printf 'repo\ttestorg/private-mirror\n' >"${TMP}/basename-entities.tsv"
pushd "$REPO" >/dev/null || exit 1
hits=$(privacy_scan_public_diff "$base" "$head" "${TMP}/basename-entities.tsv")
rc=$?
popd >/dev/null || exit 1
if [[ "$rc" -eq 1 && "$hits" == *'[private-repo]'* ]]; then
	pass "public README diff with identifier basename is flagged"
else
	fail "public README basename diff" "rc=$rc hits=$hits"
fi

# Only a verified public tree can establish that an entity is already public.
(
	cd "$REPO" || exit 1
	printf '%s\n' 'https://www.vendor.example/' >vendor.txt
	git add vendor.txt
	git commit -qm 'publish vendor domain'
	printf '%s\n' 'https://www.vendor.example/?page_id=1' 'new-private.example' >>vendor.txt
	git add vendor.txt
	git commit -qm 'update vendor and add private domain'
) || fail "could not seed public entity diff"
public_base=$(git -C "$REPO" rev-parse HEAD~1)
public_tip=$(git -C "$REPO" rev-parse HEAD)
printf 'repo\ttestorg/vendor.example\nclient\tvendor.example\nclient\tnew-private.example\n' >"${TMP}/public-entities.tsv"
pushd "$REPO" >/dev/null || exit 1
hits=$(privacy_scan_public_diff "$public_base" "$public_tip" "${TMP}/public-entities.tsv" "$public_base")
rc=$?
if [[ "$rc" -eq 1 && "$hits" == *'[private-client]'* && "$hits" != *'[private-repo]'* ]]; then
	pass "public base domain allowed while new private client remains blocked"
else
	fail "public base domain and private client" "rc=$rc hits=$hits"
fi
hits=$(privacy_scan_public_text 'https://www.vendor.example/?page_id=1' "${TMP}/public-entities.tsv" '' '' "$public_base")
rc=$?
if [[ "$rc" -eq 0 && -z "$hits" ]]; then
	pass "public text permits entities present in verified public tree"
else
	fail "public text verified tree" "rc=$rc hits=$hits"
fi
hits=$(privacy_scan_public_text 'https://www.vendor.example/?page_id=1' "${TMP}/public-entities.tsv")
rc=$?
if [[ "$rc" -eq 1 && "$hits" == *'[private-repo]'* && "$hits" == *'[private-client]'* ]]; then
	pass "public text without verified tree fails closed"
else
	fail "public text without verified tree" "rc=$rc hits=$hits"
fi
popd >/dev/null || exit 1

# A longer public token must not exempt a standalone private basename.
(
	cd "$REPO" || exit 1
	printf '%s\n' 'private-project-template' >basename.txt
	git add basename.txt
	git commit -qm 'publish longer basename only'
) || fail "could not seed basename boundary fixture"
boundary_tree=$(git -C "$REPO" rev-parse HEAD)
printf 'repo\ttestorg/private-project\n' >"${TMP}/boundary-entities.tsv"
pushd "$REPO" >/dev/null || exit 1
hits=$(privacy_scan_public_text 'See private-project for details' "${TMP}/boundary-entities.tsv" '' '' "$boundary_tree")
rc=$?
popd >/dev/null || exit 1
if [[ "$rc" -eq 1 && "$hits" == *'[private-repo]'* ]]; then
	pass "longer hyphenated public name does not exempt private basename"
else
	fail "public basename exemption must use detector boundaries (rc=$rc)"
fi

# -----------------------------------------------------------------------------
# Test 2: sanitised TODO.md → does not block
# -----------------------------------------------------------------------------
(
	cd "$REPO" || exit 1
	cat >TODO.md <<'EOF'
- [x] r005 Sync private mirror repos (see local routine config) run:custom/scripts/mirror-sync.sh
EOF
	git add TODO.md
	git commit -m 'sanitise TODO' --quiet
) || fail "could not seed test 2 repo state"

base=$(git -C "$REPO" rev-parse HEAD~1)
head=$(git -C "$REPO" rev-parse HEAD)

pushd "$REPO" >/dev/null || exit 1
hits=$(privacy_scan_diff "$base" "$head" "$SLUGS_FILE")
rc=$?
popd >/dev/null || exit 1
if [[ "$rc" -eq 0 && -z "$hits" ]]; then
	pass "sanitised TODO.md diff is not flagged"
else
	fail "sanitised diff incorrectly flagged (rc=$rc hits=$hits)"
fi

# -----------------------------------------------------------------------------
# Test 3: diff in src/ is scanned under the public-repo full-surface default
# -----------------------------------------------------------------------------
(
	cd "$REPO" || exit 1
	mkdir -p src
	cat >src/code.ts <<'EOF'
// reference to testorg/private-mirror in source code (private handling)
const MIRROR = "testorg/private-mirror";
EOF
	git add src/code.ts
	git commit -m 'add source reference' --quiet
) || fail "could not seed test 3 repo state"

base=$(git -C "$REPO" rev-parse HEAD~1)
head=$(git -C "$REPO" rev-parse HEAD)

pushd "$REPO" >/dev/null || exit 1
hits=$(privacy_scan_diff "$base" "$head" "$SLUGS_FILE")
rc=$?
popd >/dev/null || exit 1
if [[ "$rc" -eq 1 ]] && printf '%s' "$hits" | grep -q 'testorg/private-mirror'; then
	pass "src/ diff with private slug is flagged"
else
	fail "src/ diff with private slug should be flagged (rc=$rc hits=$hits)"
fi

# Test 3b: local/private path in source code → blocks even with empty slug list
EMPTY_SLUGS_FILE="${TMP}/empty-slugs.txt"
: >"$EMPTY_SLUGS_FILE"
(
	cd "$REPO" || exit 1
	cat >src/local_path.ts <<'EOF'
const WORKTREE = "/Users/example/Git/private-project";
EOF
	git add src/local_path.ts
	git commit -m 'add local path reference' --quiet
) || fail "could not seed test 3b repo state"

base=$(git -C "$REPO" rev-parse HEAD~1)
head=$(git -C "$REPO" rev-parse HEAD)

pushd "$REPO" >/dev/null || exit 1
hits=$(privacy_scan_diff "$base" "$head" "$EMPTY_SLUGS_FILE")
rc=$?
popd >/dev/null || exit 1
if [[ "$rc" -eq 1 ]] && printf '%s' "$hits" | grep -q '\[local-path\]'; then
	pass "diff with local path is flagged without exposing raw path"
else
	fail "local path diff should be flagged generically (rc=$rc hits=$hits)"
fi

# =============================================================================
# t1969: privacy_is_target_public stub-based tests (via cache pre-seeding)
# =============================================================================

#######################################
# Pre-seed the privacy cache with a given slug/privacy pair. Optionally
# back-date the entry by age_seconds to exercise TTL expiry.
#######################################
_seed_cache() {
	local slug="$1"
	local private_bool="$2"
	local age_seconds="${3:-0}"
	local now
	now=$(date +%s)
	local checked_at=$((now - age_seconds))
	if [[ ! -f "$PRIVACY_CACHE_FILE" ]]; then
		printf '{}\n' >"$PRIVACY_CACHE_FILE"
	fi
	local tmp
	tmp=$(mktemp "${TMP}/cache.XXXXXX")
	jq --arg slug "$slug" \
		--argjson private "$private_bool" \
		--argjson ca "$checked_at" \
		'.[$slug] = {private: $private, checked_at: $ca}' \
		"$PRIVACY_CACHE_FILE" >"$tmp" || {
		rm -f "$tmp"
		printf 'Error: failed to update cache file at %s\n' "$PRIVACY_CACHE_FILE" >&2
		return 1
	}
	mv "$tmp" "$PRIVACY_CACHE_FILE"
	return 0
}

# Reset cache so each test starts clean
printf '{}\n' >"$PRIVACY_CACHE_FILE"

# Test: cached public (SSH URL) → exit 0
_seed_cache "owner/public-ssh" false 0
if privacy_is_target_public "git@github.com:owner/public-ssh.git"; then
	pass "is_target_public: cached public (SSH URL) returns 0"
else
	fail "is_target_public: cached public (SSH URL) should return 0"
fi

# Test: cached public (HTTPS URL without .git) → exit 0
_seed_cache "owner/public-https" false 0
if privacy_is_target_public "https://github.com/owner/public-https"; then
	pass "is_target_public: cached public (HTTPS URL no .git) returns 0"
else
	fail "is_target_public: cached public (HTTPS URL no .git) should return 0"
fi

# Test: cached private → non-zero (exit 1)
_seed_cache "owner/private-repo" true 0
privacy_is_target_public "git@github.com:owner/private-repo.git"
rc=$?
if [[ "$rc" -eq 1 ]]; then
	pass "is_target_public: cached private returns exit 1"
else
	fail "is_target_public: cached private should return 1 (got $rc)"
fi

# Test: non-github URL → exit 2 (fail-open / unknown)
privacy_is_target_public "git@gitlab.com:owner/repo.git"
rc=$?
if [[ "$rc" -eq 2 ]]; then
	pass "is_target_public: non-github URL returns 2 (fail-open)"
else
	fail "is_target_public: non-github URL should return 2 (got $rc)"
fi

# Test: completely unparseable URL → exit 2
privacy_is_target_public "not-a-url"
rc=$?
if [[ "$rc" -eq 2 ]]; then
	pass "is_target_public: unparseable URL returns 2 (fail-open)"
else
	fail "is_target_public: unparseable URL should return 2 (got $rc)"
fi

# A stale cache must trigger a fresh probe. Stub only the probe transport so
# GitHub availability and account-level cooldowns cannot change this test.
cat >"${TMP}/fresh-public-probe" <<'PROBE'
#!/usr/bin/env bash
printf 'false\n'
PROBE
chmod +x "${TMP}/fresh-public-probe"
_seed_cache "owner/stale-public" true 9999
PRIVACY_GH_BIN="${TMP}/fresh-public-probe" PRIVACY_CACHE_TTL=1 privacy_is_target_public "git@github.com:owner/stale-public.git"
rc=$?
if [[ "$rc" -eq 0 ]]; then
	pass "is_target_public: stale cache entry is refreshed via fresh probe"
else
	fail "is_target_public: stale cache should have been refreshed (got $rc)"
fi

# Reset cache for hook-dispatch tests
printf '{}\n' >"$PRIVACY_CACHE_FILE"

# =============================================================================
# t1969: full-hook dispatch tests
# =============================================================================

HOOK="${SCRIPT_DIR}/../hooks/privacy-guard-pre-push.sh"

if [[ ! -x "$HOOK" ]]; then
	fail "hook dispatch: hook script not found at $HOOK"
else
	# Prepare a small git repo with a clean commit and a polluted commit
	HOOK_REPO="${TMP}/hook-test-repo"
	mkdir -p "$HOOK_REPO"
	(
		cd "$HOOK_REPO" || exit 1
		git init --quiet
		git config user.email 'test@example.com'
		git config user.name 'Test'
		git config commit.gpgsign false
		git commit --allow-empty -m 'init' --quiet
		printf 'clean content no private slugs\n' >TODO.md
		git add TODO.md
		git commit -m 'clean' --quiet
		# Use a slug from our test repos.json (testorg/private-mirror —
		# registered with mirror_upstream in the test fixture above).
		# `printf --` ends option parsing so the leading "- [x]" doesn't
		# get interpreted as a printf flag.
		printf -- '- [x] rNNN testorg/private-mirror leak test\n' >TODO.md
		git add TODO.md
		git commit -m 'leak' --quiet
	) || fail "hook dispatch: could not seed hook-test repo"

	CLEAN_HEAD=$(git -C "$HOOK_REPO" rev-parse HEAD~1)
	LEAK_HEAD=$(git -C "$HOOK_REPO" rev-parse HEAD)
	INIT_HEAD=$(git -C "$HOOK_REPO" rev-parse HEAD~2)

	# Helper: run the hook in the hook-test repo with given args and ref list
	_run_hook() {
		local remote_name="$1"
		local remote_url="$2"
		local ref_line="$3"
		pushd "$HOOK_REPO" >/dev/null || return 99
		PRIVACY_REPOS_CONFIG="$PRIVACY_REPOS_CONFIG" \
			PRIVACY_CACHE_FILE="$PRIVACY_CACHE_FILE" \
			printf '%s\n' "$ref_line" |
			bash "$HOOK" "$remote_name" "$remote_url" >"${TMP}/hook-output" 2>&1
		local rc=$?
		popd >/dev/null || return 99
		return "$rc"
	}

# Test: public target + clean diff → exit 0
	_seed_cache "test/public" false 0
	_run_hook "origin" "git@github.com:test/public.git" \
		"refs/heads/main ${CLEAN_HEAD} refs/heads/main ${INIT_HEAD}"
	rc=$?
	if [[ "$rc" -eq 0 ]]; then
		pass "hook dispatch: public target + clean diff → exit 0"
	else
		fail "hook dispatch: public target + clean diff should exit 0 (got $rc)"
	fi

	# Test: public target + leak diff → exit 1 (BLOCKED)
	_seed_cache "test/public" false 0
	_run_hook "origin" "git@github.com:test/public.git" \
		"refs/heads/main ${LEAK_HEAD} refs/heads/main ${CLEAN_HEAD}"
	rc=$?
	if [[ "$rc" -eq 1 ]]; then
		pass "hook dispatch: public target + leak diff → exit 1 (blocked)"
	else
		fail "hook dispatch: public target + leak diff should exit 1 (got $rc)"
	fi

	# Test: private target + leak diff → exit 0 (fast path, no scan)
	_seed_cache "test/private" true 0
	_run_hook "origin" "git@github.com:test/private.git" \
		"refs/heads/main ${LEAK_HEAD} refs/heads/main ${CLEAN_HEAD}"
	rc=$?
	if [[ "$rc" -eq 0 ]]; then
		pass "hook dispatch: private target + leak diff → exit 0 (fast path)"
	else
		fail "hook dispatch: private target should exit 0 without scanning (got $rc)"
	fi

	# Test: public target + source leak diff → exit 1 (full-surface scan)
	_seed_cache "test/public" false 0
	(
		cd "$HOOK_REPO" || exit 1
		mkdir -p src
		printf 'const leaked = "testorg/private-mirror";\n' >src/leak.js
		git add src/leak.js
		git commit -m 'source leak' --quiet
	) || fail "hook dispatch: could not seed source leak"
	SOURCE_LEAK_HEAD=$(git -C "$HOOK_REPO" rev-parse HEAD)
	SOURCE_LEAK_BASE=$(git -C "$HOOK_REPO" rev-parse HEAD~1)
	_run_hook "origin" "git@github.com:test/public.git" \
		"refs/heads/main ${SOURCE_LEAK_HEAD} refs/heads/main ${SOURCE_LEAK_BASE}"
	rc=$?
	if [[ "$rc" -eq 1 ]]; then
		pass "hook dispatch: public target + source leak diff → exit 1 (blocked)"
	else
		fail "hook dispatch: source leak should exit 1 (got $rc)"
	fi

	# Test: PRIVACY_GUARD_DISABLE=1 bypass → exit 0 regardless of leak
	# NOTE: env vars must be applied to `bash "$HOOK"` (right side of pipe),
	# NOT to `printf` (left side). A pipeline's processes inherit separately.
	_seed_cache "test/public" false 0
	pushd "$HOOK_REPO" >/dev/null || exit 1
	printf 'refs/heads/main %s refs/heads/main %s\n' "$LEAK_HEAD" "$CLEAN_HEAD" |
		PRIVACY_GUARD_DISABLE=1 \
			PRIVACY_REPOS_CONFIG="$PRIVACY_REPOS_CONFIG" \
			PRIVACY_CACHE_FILE="$PRIVACY_CACHE_FILE" \
			bash "$HOOK" origin "git@github.com:test/public.git" >/dev/null 2>&1
	rc=$?
	popd >/dev/null || exit 1
	if [[ "$rc" -eq 0 ]]; then
		pass "hook dispatch: PRIVACY_GUARD_DISABLE=1 bypasses scan → exit 0"
	else
		fail "hook dispatch: PRIVACY_GUARD_DISABLE=1 should bypass scan (got $rc)"
	fi

	# Test: branch deletion (local SHA all zeros) → exit 0, no scan
	_seed_cache "test/public" false 0
	_run_hook "origin" "git@github.com:test/public.git" \
		"refs/heads/main 0000000000000000000000000000000000000000 refs/heads/main ${CLEAN_HEAD}"
	rc=$?
	if [[ "$rc" -eq 0 ]]; then
		pass "hook dispatch: branch deletion (zeros local SHA) → exit 0"
	else
		fail "hook dispatch: branch deletion should exit 0 without scanning (got $rc)"
	fi

	# GH#34504: an existing feature imports a public entity from the default tip.
	git -C "$HOOK_REPO" remote add origin 'git@github.com:test/private.git'
	git -C "$HOOK_REPO" remote set-url --push origin 'git@github.com:test/public.git'
	(
		cd "$HOOK_REPO" || exit 1
		git checkout -qb split-target "$CLEAN_HEAD"
		printf 'new reference to testorg/private-mirror\n' >TODO.md
		git add TODO.md
		git commit -qm 'split target entity'
		git update-ref refs/remotes/origin/main "$LEAK_HEAD"
		git symbolic-ref refs/remotes/origin/HEAD refs/remotes/origin/main
	) || fail "hook dispatch: could not seed split-target fixture"
	SPLIT_HEAD=$(git -C "$HOOK_REPO" rev-parse HEAD)
	for SPLIT_BASE in "$CLEAN_HEAD" 0000000000000000000000000000000000000000; do
		_run_hook origin "git@github.com:test/public.git" \
			"refs/heads/split-target ${SPLIT_HEAD} refs/heads/split-target ${SPLIT_BASE}"
		rc=$?
		if [[ "$rc" -eq 1 ]] && grep -q 'private references' "${TMP}/hook-output"; then
			pass "hook dispatch: private fetch tree cannot exempt public push (base=$SPLIT_BASE)"
		else
			fail "hook dispatch: split fetch/push repositories must retain strict scanning (rc=$rc)"
		fi
	done
	git -C "$HOOK_REPO" remote remove origin
	git -C "$HOOK_REPO" update-ref refs/remotes/origin/main "$LEAK_HEAD"
	_run_hook origin "git@github.com:test/public.git" \
		"refs/heads/split-target ${SPLIT_HEAD} refs/heads/split-target ${CLEAN_HEAD}"
	rc=$?
	if [[ "$rc" -eq 1 ]] && grep -q 'private references' "${TMP}/hook-output"; then
		pass "hook dispatch: unknown fetch identity cannot exempt public push"
	else
		fail "hook dispatch: unknown fetch identity must retain strict scanning (rc=$rc)"
	fi
	git -C "$HOOK_REPO" remote add origin 'https://github.com/test/public.git'
	(
		cd "$HOOK_REPO" || exit 1
		git checkout -qb feature "$CLEAN_HEAD"
		printf 'feature content\n' >feature.txt
		git add feature.txt
		git commit -qm 'feature base'
		git update-ref refs/remotes/origin/main "$LEAK_HEAD"
		git symbolic-ref refs/remotes/origin/HEAD refs/remotes/origin/main
		git merge --no-ff -qm 'merge public main' "$LEAK_HEAD"
	) || fail "hook dispatch: could not seed default-branch merge"
	MERGED_HEAD=$(git -C "$HOOK_REPO" rev-parse HEAD)
	FEATURE_BASE=$(git -C "$HOOK_REPO" rev-parse HEAD^1)
	_seed_cache "test/public" false 0
	_run_hook origin "git@github.com:test/public.git" \
		"refs/heads/feature ${MERGED_HEAD} refs/heads/feature ${FEATURE_BASE}"
	rc=$?
	if [[ "$rc" -eq 0 ]]; then
		pass "hook dispatch: merge imports already-public entity → allowed"
	else
		fail "hook dispatch: public default-branch line should be excluded (got $rc)"
	fi

	(
		cd "$HOOK_REPO" || exit 1
		printf 'testorg/local-only new feature entity\n' >>TODO.md
		git add TODO.md
		git commit -qm 'new feature entity'
	) || fail "hook dispatch: could not seed feature entity"
	FEATURE_LEAK=$(git -C "$HOOK_REPO" rev-parse HEAD)
	for ENTITY_BASE in "$FEATURE_BASE" "$MERGED_HEAD"; do
		_run_hook origin "git@github.com:test/public.git" \
			"refs/heads/feature ${FEATURE_LEAK} refs/heads/feature ${ENTITY_BASE}"
		rc=$?
		if [[ "$rc" -eq 1 ]] && grep -q 'TODO.md:2:' "${TMP}/hook-output" &&
			! grep -q 'TODO.md:1:' "${TMP}/hook-output"; then
			pass "hook dispatch: own entity blocked, only new line reported (base=$ENTITY_BASE)"
		else
			fail "hook dispatch: own entity must block without reporting public line (got $rc)"
		fi
	done
	_run_hook origin "git@github.com:test/public.git" \
		"refs/heads/new ${MERGED_HEAD} refs/heads/new 0000000000000000000000000000000000000000"
	rc=$?
	if [[ "$rc" -eq 0 ]]; then
		pass "hook dispatch: new clean branch retains merge-base behavior"
	else
		fail "hook dispatch: new clean branch should pass (got $rc)"
	fi
	_run_hook origin "git@github.com:test/public.git" \
		"refs/heads/new ${FEATURE_LEAK} refs/heads/new 0000000000000000000000000000000000000000"
	rc=$?
	if [[ "$rc" -eq 1 ]] && grep -q 'TODO.md:2:' "${TMP}/hook-output"; then
		pass "hook dispatch: new branch still blocks own entity"
	else
		fail "hook dispatch: new branch with entity should block (got $rc)"
	fi
	git -C "$HOOK_REPO" update-ref -d refs/remotes/origin/HEAD
	git -C "$HOOK_REPO" update-ref refs/tags/origin/main "$FEATURE_LEAK"
	_run_hook origin "git@github.com:test/public.git" \
		"refs/heads/feature ${FEATURE_LEAK} refs/heads/feature ${FEATURE_BASE}"
	rc=$?
	if [[ "$rc" -eq 1 ]] && grep -q 'TODO.md:2:' "${TMP}/hook-output"; then
		pass "hook dispatch: local tag cannot impersonate public default tip"
	else
		fail "hook dispatch: local tag must not exempt unpublished content (got $rc)"
	fi
	git -C "$HOOK_REPO" update-ref -d refs/tags/origin/main
	(
		cd "$HOOK_REPO" || exit 1
		git checkout -qb edge-public "$LEAK_HEAD"
		printf 'testorg/private-\000mirror\n' >binary.txt
		printf '%s\n' '-----BEGIN PRI''VATE KEY-----' 'synthetic fixture only' >secret.txt
		git add binary.txt secret.txt
		git commit -qm 'public edge fixtures'
		git update-ref refs/remotes/origin/main HEAD
	) || fail "hook dispatch: could not seed edge fixtures"
	EDGE_PUBLIC=$(git -C "$HOOK_REPO" rev-parse HEAD)
	pushd "$HOOK_REPO" >/dev/null || exit 1
	EDGE_DIFF=$'diff --git a/TODO.md b/TODO.md\n+++ b/TODO.md\n@@ -0,0 +1 @@\n+- [x] rNNN testorg/private-mirror leak test\ndiff --git "a/z\\tquoted.txt" "b/z\\tquoted.txt"\n+++ "b/z\\tquoted.txt"\n@@ -0,0 +1 @@\n+- [x] rNNN testorg/private-mirror leak test\ndiff --git a/binary.txt b/binary.txt\n+++ b/binary.txt\n@@ -0,0 +1 @@\n+testorg/private-mirror\ndiff --git a/new.txt b/new.txt\n+++ b/new.txt\n@@ -0,0 +1 @@\n+- [x] rNNN testorg/private-mirror leak test'
	EDGE_OUTPUT=$(_privacy_exclude_public_lines "$EDGE_DIFF" "$EDGE_PUBLIC")
	rc=$?
	popd >/dev/null || exit 1
	if [[ "$rc" -eq 0 ]] && [[ $(printf '%s\n' "$EDGE_OUTPUT" | grep -c '^+-') -eq 2 ]]; then
		pass "public filter: quoted and missing paths cannot borrow another file's exemption"
	else
		fail "public filter: exact public line must be excluded only in its own file"
	fi
	if printf '%s\n' "$EDGE_OUTPUT" | grep -q '^+testorg/private-mirror$'; then
		pass "public filter: NUL bytes cannot create an exact-line match"
	else
		fail "public filter: binary public blob must not exempt different text"
	fi
	# GH#34504 / GH#43397: a branch commit on top of EDGE_PUBLIC that adds a
	# secret line already present on origin/main must still block — public-tree
	# entity exemptions never apply to secret scanning.
	(
		cd "$HOOK_REPO" || exit 1
		git checkout -qb edge-secret "$EDGE_PUBLIC"
		printf '%s\n' '-----BEGIN PRI''VATE KEY-----' 'synthetic branch fixture' >>secret.txt
		git add secret.txt
		git commit -qm 'branch adds already-public secret line'
		git checkout -q edge-public
	) || fail "hook dispatch: could not seed edge-secret fixture"
	EDGE_SECRET_BRANCH=$(git -C "$HOOK_REPO" rev-parse edge-secret)
	_run_hook origin "git@github.com:test/public.git" \
		"refs/heads/feature ${EDGE_SECRET_BRANCH} refs/heads/feature ${FEATURE_BASE}"
	rc=$?
	if [[ "$rc" -eq 1 ]] && grep -q 'secret/private-key material' "${TMP}/hook-output"; then
		pass "hook dispatch: branch-authored secret matching public line still blocks"
	else
		fail "hook dispatch: public entity exemption must not affect secret scan (got $rc)"
	fi
	(
		cd "$HOOK_REPO" || exit 1
		printf -- '- [x] rNNN testorg/local-only leak test\n' >>TODO.md
		printf -- '- [x] rNNN testorg/local-only leak test\n' >$'z\tquoted.txt'
		git add TODO.md $'z\tquoted.txt'
		git commit -qm 'quoted-path feature entity'
	) || fail "hook dispatch: could not seed quoted-path entity"
	QUOTED_HEAD=$(git -C "$HOOK_REPO" rev-parse HEAD)
	_run_hook origin "git@github.com:test/public.git" \
		"refs/heads/feature ${QUOTED_HEAD} refs/heads/feature ${EDGE_PUBLIC}"
	rc=$?
	if [[ "$rc" -eq 1 ]] && grep -q 'private references' "${TMP}/hook-output"; then
		pass "hook dispatch: candidate filtering preserves quoted-path exemption boundary"
	else
		fail "hook dispatch: quoted-path entity must remain blocked after filtering (got $rc)"
	fi
	git -C "$HOOK_REPO" update-ref -d refs/remotes/origin/HEAD
	git -C "$HOOK_REPO" update-ref -d refs/remotes/origin/main
	_run_hook origin "git@github.com:test/public.git" \
		"refs/heads/feature ${MERGED_HEAD} refs/heads/feature ${FEATURE_BASE}"
	rc=$?
	if [[ "$rc" -eq 1 ]] && grep -q 'TODO.md:1:' "${TMP}/hook-output"; then
		pass "hook dispatch: unknown default tip retains full entity scan"
	else
		fail "hook dispatch: unknown default tip must not exempt entities (got $rc)"
	fi

	# GH#41419: origin/HEAD outlived a default-branch rename and now dangles.
	# A new branch must diff against the live default, not the empty tree.
	git -C "$HOOK_REPO" update-ref refs/remotes/origin/main "$MERGED_HEAD"
	git -C "$HOOK_REPO" symbolic-ref refs/remotes/origin/HEAD refs/remotes/origin/dev
	_run_hook origin "git@github.com:test/public.git" \
		"refs/heads/renamed ${MERGED_HEAD} refs/heads/renamed 0000000000000000000000000000000000000000"
	rc=$?
	if [[ "$rc" -eq 0 ]] && grep -q 'points at missing origin/dev' "${TMP}/hook-output"; then
		pass "hook dispatch: dangling origin/HEAD falls back to verified origin/main"
	else
		fail "hook dispatch: dangling origin/HEAD must not widen to a full scan (got $rc)"
	fi
	_run_hook origin "git@github.com:test/public.git" \
		"refs/heads/renamed ${FEATURE_LEAK} refs/heads/renamed 0000000000000000000000000000000000000000"
	rc=$?
	if [[ "$rc" -eq 1 ]] && grep -q 'TODO.md:2:' "${TMP}/hook-output" &&
		! grep -q 'TODO.md:1:' "${TMP}/hook-output"; then
		pass "hook dispatch: dangling origin/HEAD reports only the pushed commit's lines"
	else
		fail "hook dispatch: dangling origin/HEAD must scan only pushed changes (got $rc)"
	fi
	git -C "$HOOK_REPO" update-ref -d refs/remotes/origin/main
	_run_hook origin "git@github.com:test/public.git" \
		"refs/heads/renamed ${MERGED_HEAD} refs/heads/renamed 0000000000000000000000000000000000000000"
	rc=$?
	if [[ "$rc" -eq 1 ]] && grep -q 'follow-default' "${TMP}/hook-output" &&
		! grep -q 'TODO.md:1:' "${TMP}/hook-output"; then
		pass "hook dispatch: dangling origin/HEAD without fallback blocks with the repair"
	else
		fail "hook dispatch: dangling origin/HEAD without fallback must block with repair (got $rc)"
	fi
	pushd "$HOOK_REPO" >/dev/null || exit 1
	git update-ref refs/remotes/origin/main "$MERGED_HEAD"
	DANGLING_BASE=$(_privacy_new_branch_diff_base "$FEATURE_LEAK" 2>/dev/null)
	popd >/dev/null || exit 1
	if [[ "$DANGLING_BASE" == "$MERGED_HEAD" ]]; then
		pass "helper: new-branch base ignores dangling origin/HEAD"
	else
		fail "helper: new-branch base must use verified origin/main (got $DANGLING_BASE)"
	fi
	git -C "$HOOK_REPO" symbolic-ref --delete refs/remotes/origin/HEAD
	git -C "$HOOK_REPO" update-ref -d refs/remotes/origin/main

	# GH#43397: rebased fork/origin pushes must not block on upstream secret-like
	# content outside the branch's own diff, while private remotes never exempt.
	(
		cd "$HOOK_REPO" || exit 1
		git checkout -qb gh43397-rebased "$EDGE_PUBLIC"
		printf 'clean branch change after rebase\n' >rebased-clean.txt
		git add rebased-clean.txt
		git commit -qm 'rebased clean feature commit'
		git checkout -qb gh43397-rebased-secret "$EDGE_PUBLIC"
		printf '%s\n' '-----BEGIN PRI''VATE KEY-----' 'synthetic branch leak' >branch-secret.txt
		git add branch-secret.txt
		git commit -qm 'rebased branch adds own secret'
	) || fail "hook dispatch: could not seed GH#43397 fixtures"
	REBASED_CLEAN=$(git -C "$HOOK_REPO" rev-parse gh43397-rebased)
	REBASED_SECRET=$(git -C "$HOOK_REPO" rev-parse gh43397-rebased-secret)
	git -C "$HOOK_REPO" update-ref refs/remotes/origin/main "$EDGE_PUBLIC"
	git -C "$HOOK_REPO" symbolic-ref refs/remotes/origin/HEAD refs/remotes/origin/main
	_seed_cache "test/public" false 0
	_seed_cache "contrib/public" false 0
	_seed_cache "test/private-upstream" true 0

	# 1. Rebased existing branch force-pushed to origin (upstream PEM outside branch diff) → allowed
	_run_hook origin "git@github.com:test/public.git" \
		"refs/heads/feature ${REBASED_CLEAN} refs/heads/feature ${FEATURE_BASE}"
	rc=$?
	if [[ "$rc" -eq 0 ]]; then
		pass "hook dispatch: rebased existing branch to origin ignores upstream PEM outside branch diff"
	else
		fail "hook dispatch: rebased existing branch to origin should pass (got $rc)"
	fi

	# 2. Rebased existing branch force-pushed to fork with stale fork/main + fresh public origin/main → allowed
	git -C "$HOOK_REPO" remote add fork "https://github.com/contrib/public.git"
	git -C "$HOOK_REPO" update-ref refs/remotes/fork/main "$CLEAN_HEAD"
	git -C "$HOOK_REPO" symbolic-ref refs/remotes/fork/HEAD refs/remotes/fork/main
	_run_hook fork "https://github.com/contrib/public.git" \
		"refs/heads/feature ${REBASED_CLEAN} refs/heads/feature ${FEATURE_BASE}"
	rc=$?
	if [[ "$rc" -eq 0 ]]; then
		pass "hook dispatch: rebased existing branch to fork with stale fork/main passes via public origin"
	else
		fail "hook dispatch: rebased existing branch to fork should pass (got $rc)"
	fi

	# 3. New branch pushed to fork with stale fork/main + fresh public origin/main → allowed
	_run_hook fork "https://github.com/contrib/public.git" \
		"refs/heads/new-fork ${REBASED_CLEAN} refs/heads/new-fork 0000000000000000000000000000000000000000"
	rc=$?
	if [[ "$rc" -eq 0 ]]; then
		pass "hook dispatch: new branch to fork with stale fork/main passes via public origin"
	else
		fail "hook dispatch: new branch to fork with stale fork/main should pass (got $rc)"
	fi

	# 4. Rebased branch whose own commit adds a PEM block → still blocked
	_run_hook fork "https://github.com/contrib/public.git" \
		"refs/heads/feature ${REBASED_SECRET} refs/heads/feature ${FEATURE_BASE}"
	rc=$?
	if [[ "$rc" -eq 1 ]] && grep -q 'branch-secret.txt:1: private-key PEM block' "${TMP}/hook-output"; then
		pass "hook dispatch: rebased fork branch adding own PEM block remains blocked"
	else
		fail "hook dispatch: rebased fork branch adding own PEM must block (got $rc)"
	fi

	# 5. Classic origin=fork (stale) + upstream=public (fresh) layout → allowed
	git -C "$HOOK_REPO" remote set-url origin "https://github.com/contrib/public.git"
	git -C "$HOOK_REPO" update-ref refs/remotes/origin/main "$CLEAN_HEAD"
	git -C "$HOOK_REPO" remote add upstream "https://github.com/test/public.git"
	git -C "$HOOK_REPO" update-ref refs/remotes/upstream/main "$EDGE_PUBLIC"
	git -C "$HOOK_REPO" symbolic-ref refs/remotes/upstream/HEAD refs/remotes/upstream/main
	_run_hook origin "https://github.com/contrib/public.git" \
		"refs/heads/feature ${REBASED_CLEAN} refs/heads/feature ${FEATURE_BASE}"
	rc=$?
	if [[ "$rc" -eq 0 ]]; then
		pass "hook dispatch: rebased branch to stale fork origin passes via public upstream"
	else
		fail "hook dispatch: rebased branch with public upstream should pass (got $rc)"
	fi

	# 6. Private upstream/origin must NEVER exempt a push to a public fork (existing & new branch)
	git -C "$HOOK_REPO" remote set-url upstream "https://github.com/test/private-upstream.git"
	git -C "$HOOK_REPO" remote set-url origin "https://github.com/test/private-upstream.git"
	git -C "$HOOK_REPO" update-ref refs/remotes/origin/main "$EDGE_PUBLIC"
	git -C "$HOOK_REPO" update-ref -d refs/remotes/fork/main
	git -C "$HOOK_REPO" symbolic-ref --delete refs/remotes/fork/HEAD
	for PRIV_BASE in "$FEATURE_BASE" 0000000000000000000000000000000000000000; do
		_run_hook fork "https://github.com/contrib/public.git" \
			"refs/heads/feature ${REBASED_CLEAN} refs/heads/feature ${PRIV_BASE}"
		rc=$?
		if [[ "$rc" -eq 1 ]] && grep -q 'secret/private-key material' "${TMP}/hook-output"; then
			pass "hook dispatch: private origin/upstream cannot exempt public fork push (base=$PRIV_BASE)"
		else
			fail "hook dispatch: private origin/upstream must not exempt public fork push (base=$PRIV_BASE rc=$rc)"
		fi
	done
	git -C "$HOOK_REPO" remote remove fork
	git -C "$HOOK_REPO" remote remove upstream
	git -C "$HOOK_REPO" remote set-url origin "https://github.com/test/public.git"
	git -C "$HOOK_REPO" symbolic-ref --delete refs/remotes/origin/HEAD
	git -C "$HOOK_REPO" update-ref -d refs/remotes/origin/main
fi

# =============================================================================
# privacy_scan_text tests (GH#21004 — review feedback on PR #20974)
# =============================================================================

# Public target paths are narrow exemptions; other scanners remain active.
for path in \~/Git/public-repo/.agents \~/Git/testorg/public-repo/subdir; do
	hits=$(privacy_scan_local_paths "$path" 'testorg/public-repo' 2>"${TMP}/allow-log")
	rc=$?
	if [[ "$rc" -eq 0 ]] && grep -q '\[privacy-scan\]\[ALLOW\]' "${TMP}/allow-log"; then
		pass "target repository path allowed with audit log"
	else
		fail "target repository path should be allowed (rc=$rc)"
	fi
done
for path in \~/Git/private-repo \~/Git/public-repo-extra \~/Git/public-repo/../private-repo /ho"me"/example/Git/public-repo /Us"ers"/example/Git/public-repo; do
	hits=$(privacy_scan_local_paths "$path" 'testorg/public-repo')
	rc=$?
	if [[ "$rc" -eq 1 && "$hits" == *'[local-path]'* ]]; then
		pass "non-exempt local path blocked"
	else
		fail "non-exempt local path must be blocked (rc=$rc)"
	fi
done
tilde='~'
redacted=$(privacy_redact_local_paths "${tilde}/Git/public-repo/docs ${tilde}/Git/private-repo" 'testorg/public-repo')
if [[ "$redacted" == "${tilde}/Git/public-repo/docs [local-path]" ]]; then
	pass "redaction preserves only target repository path"
else
	fail "redaction should preserve target repository path"
fi

TEXT_SLUGS_FILE="${TMP}/text-slugs.txt"
printf 'testorg/private-mirror\ntestorg/local-only\n' >"$TEXT_SLUGS_FILE"

# Test: full slug match in text body → returns 1 with slug on stdout
hits=$(privacy_scan_text "See testorg/private-mirror for details" "$TEXT_SLUGS_FILE")
rc=$?
if [[ "$rc" -eq 1 ]] && printf '%s' "$hits" | grep -qF 'testorg/private-mirror'; then
	pass "scan_text: full slug in text → flagged"
else
	fail "scan_text: full slug in text should be flagged (rc=$rc hits=$hits)"
fi

# Test: local path match in text body → returns 1 with generic placeholder
hits=$(privacy_scan_text "See /Users/example/Git/private-project for details" "$TEXT_SLUGS_FILE")
rc=$?
if [[ "$rc" -eq 1 ]] && printf '%s' "$hits" | grep -q '\[local-path\]' && ! printf '%s' "$hits" | grep -q '/Users/example'; then
	pass "scan_text: local path in text → flagged generically"
else
	fail "scan_text: local path should be flagged generically (rc=$rc hits=$hits)"
fi

# Test: clean text → returns 0, no hits
hits=$(privacy_scan_text "See testorg/public-repo for details" "$TEXT_SLUGS_FILE")
rc=$?
if [[ "$rc" -eq 0 && -z "$hits" ]]; then
	pass "scan_text: clean text → not flagged"
else
	fail "scan_text: clean text should not be flagged (rc=$rc hits=$hits)"
fi

# Test: bare basename word-boundary match → returns 1
hits=$(privacy_scan_text "Syncing private-mirror with upstream" "$TEXT_SLUGS_FILE")
rc=$?
if [[ "$rc" -eq 1 ]] && printf '%s' "$hits" | grep -q 'private-mirror'; then
	pass "scan_text: bare basename with word boundaries → flagged"
else
	fail "scan_text: bare basename should be flagged (rc=$rc hits=$hits)"
fi

# Test: bare basename embedded inside a longer token → NOT flagged (word boundary)
hits=$(privacy_scan_text "syncing myprivate-mirrorcopy with upstream" "$TEXT_SLUGS_FILE")
rc=$?
if [[ "$rc" -eq 0 ]]; then
	pass "scan_text: basename embedded in longer token → not flagged (word boundary guard)"
else
	fail "scan_text: basename embedded in longer token should not be flagged (rc=$rc hits=$hits)"
fi

# Test: GH#21004 — repo name with '.' (ERE metachar) does not false-positive
# "local.only" should not match "local-only" or any arbitrary char.
DOTSLUG_FILE="${TMP}/dot-slug.txt"
printf 'testorg/my.project\n' >"$DOTSLUG_FILE"
hits=$(privacy_scan_text "discussing myXproject integration" "$DOTSLUG_FILE")
rc=$?
if [[ "$rc" -eq 0 ]]; then
	pass "scan_text: dot in repo name escaped — no false-positive on non-dot char"
else
	fail "scan_text: dot in repo name must be escaped to prevent false-positive (rc=$rc hits=$hits)"
fi

# Test: GH#21004 — repo name with '.' correctly matches literal dot
hits=$(privacy_scan_text "discussing my.project integration" "$DOTSLUG_FILE")
rc=$?
if [[ "$rc" -eq 1 ]] && printf '%s' "$hits" | grep -q 'my\.project\|my.project'; then
	pass "scan_text: dot in repo name escaped — literal dot still matches"
else
	fail "scan_text: literal dot in repo name should still match (rc=$rc hits=$hits)"
fi

# Test: GH#21004 — last-line handling (slugs file without trailing newline)
NONL_FILE="${TMP}/no-newline-slugs.txt"
printf 'testorg/no-newline-slug' >"$NONL_FILE"   # intentionally no trailing \n
hits=$(privacy_scan_text "see testorg/no-newline-slug for details" "$NONL_FILE")
rc=$?
if [[ "$rc" -eq 1 ]] && printf '%s' "$hits" | grep -qF 'testorg/no-newline-slug'; then
	pass "scan_text: last line without trailing newline is processed"
else
	fail "scan_text: last line without trailing newline should be processed (rc=$rc hits=$hits)"
fi

# -----------------------------------------------------------------------------
# Summary
# -----------------------------------------------------------------------------
printf '\n'
if [[ "$TESTS_FAILED" -eq 0 ]]; then
	printf '%sAll %d test(s) passed%s\n' "$GREEN" "$TESTS_RUN" "$NC"
	exit 0
fi
printf '%s%d of %d test(s) failed%s\n' "$RED" "$TESTS_FAILED" "$TESTS_RUN" "$NC"
exit 1
