#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Marcus Quinn
# Unit tests for GH#41328 (t19516): fixture-dependency-derive.sh

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/../../.." && pwd)"
DERIVE="${REPO_ROOT}/.agents/scripts/fixture-dependency-derive.sh"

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

printf '=== GH#41328 Fixture Dependency Derivation Tests ===\n'

root_dir="${TMP_ROOT}/scripts"
mkdir -p "${root_dir}/sub"

# Build synthetic graph with transitive deps, cycle, subdir, shellcheck hint, and ES import
cat >"${root_dir}/entry.sh" <<'EOF'
#!/usr/bin/env bash
source "${SCRIPT_DIR}/lib-a.sh"
_source_shared_module_with_retry "${BASH_SOURCE[0]%/*}/sub/lib-sub.sh"
EOF
chmod +x "${root_dir}/entry.sh"

cat >"${root_dir}/lib-a.sh" <<'EOF'
#!/usr/bin/env bash
# shellcheck source=./lib-b.sh
source "$helper_var"
EOF

cat >"${root_dir}/lib-b.sh" <<'EOF'
#!/usr/bin/env bash
# Cycle back to lib-a.sh
source "${_DIR:-$HOME/.aidevops/agents/scripts}/lib-a.sh"
EOF

cat >"${root_dir}/sub/lib-sub.sh" <<'EOF'
#!/usr/bin/env bash
echo ok
EOF

cat >"${root_dir}/mod-a.mjs" <<'EOF'
import { x } from "./mod-b.mjs";
export const y = x;
EOF

cat >"${root_dir}/mod-b.mjs" <<'EOF'
export const x = 1;
EOF

# 1. Transitive closure + cycle tolerance + subdir + shellcheck hint
list_out=$(bash "$DERIVE" list --root "$root_dir" entry.sh)
assert_contains "$list_out" "entry.sh" "list includes entry.sh"
assert_contains "$list_out" "lib-a.sh" "list includes direct dep lib-a.sh"
assert_contains "$list_out" "lib-b.sh" "list includes shellcheck-annotated transitive dep lib-b.sh"
assert_contains "$list_out" "sub/lib-sub.sh" "list includes nested subdir dep sub/lib-sub.sh"

# 2. Copy preserves relative hierarchy and executable bit
dest_dir="${TMP_ROOT}/dest"
bash "$DERIVE" copy --root "$root_dir" --dest "$dest_dir" entry.sh
[[ -x "${dest_dir}/entry.sh" ]] && pass "copy preserves executable bit on entry.sh" || fail "copy lost executable bit on entry.sh"
[[ -f "${dest_dir}/sub/lib-sub.sh" ]] && pass "copy preserves nested sub/lib-sub.sh" || fail "copy missed sub/lib-sub.sh"
[[ -f "${dest_dir}/lib-b.sh" ]] && pass "copy includes transitive lib-b.sh" || fail "copy missed lib-b.sh"

# 3. Missing literal dependency fails loudly naming path and file:line
cat >"${root_dir}/broken.sh" <<'EOF'
#!/usr/bin/env bash
source "${SCRIPT_DIR}/does-not-exist.sh"
EOF
broken_rc=0
broken_err=$(bash "$DERIVE" list --root "$root_dir" broken.sh 2>&1) || broken_rc=$?
assert_eq "$broken_rc" "1" "missing dependency exits 1"
assert_contains "$broken_err" "does-not-exist.sh" "missing dependency names missing file"
assert_contains "$broken_err" "broken.sh:2" "missing dependency names referencing file:line"

# 4. --strict-dynamic fails loudly on unannotated dynamic source
cat >"${root_dir}/dynamic.sh" <<'EOF'
#!/usr/bin/env bash
source "$some_dynamic_var"
EOF
dyn_rc=0
dyn_err=$(bash "$DERIVE" list --root "$root_dir" --strict-dynamic dynamic.sh 2>&1) || dyn_rc=$?
assert_eq "$dyn_rc" "1" "--strict-dynamic exits 1 on unannotated dynamic source"
assert_contains "$dyn_err" "dynamic.sh:2" "--strict-dynamic names referencing file:line"

# 5. Relative ES module import derivation
js_out=$(bash "$DERIVE" list --root "$root_dir" mod-a.mjs)
assert_contains "$js_out" "mod-a.mjs" "JS list includes entry mod-a.mjs"
assert_contains "$js_out" "mod-b.mjs" "JS list derives relative import mod-b.mjs"

# 6. Production entry roots resolve cleanly (the two GH#41281/GH#41284 roots)
prod_out=$(bash "$DERIVE" list --root "${REPO_ROOT}/.agents/scripts" pulse-lifecycle-helper.sh oauth-pool-helper.sh)
assert_contains "$prod_out" "launchd-domain-lib.sh" "production roots derive launchd-domain-lib.sh"
assert_contains "$prod_out" "portable-stat.sh" "production roots derive portable-stat.sh"

printf '\n=== Summary: %d passed, %d failed ===\n' "$PASS_COUNT" "$FAIL_COUNT"
if [[ "$FAIL_COUNT" -gt 0 ]]; then
	exit 1
fi
exit 0
