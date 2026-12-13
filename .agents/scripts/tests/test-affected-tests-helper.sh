#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
# GH#42821: affected-tests-helper selects Node .mjs suites for plugin/script module changes.

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
HELPER="$SCRIPT_DIR/../affected-tests-helper.sh"
PASS=0
FAIL=0

check() {
	local name="$1" expected="$2" actual="$3"
	if [[ "$actual" == "$expected" ]]; then
		PASS=$((PASS + 1))
	else
		FAIL=$((FAIL + 1))
		printf 'FAIL: %s\n  expected: %s\n  actual:   %s\n' "$name" "$expected" "$actual"
	fi
	return 0
}

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
REPO="$TMP/repo"
PLUGIN=".agents/plugins/opencode-aidevops"
mkdir -p "$REPO/$PLUGIN/tests" "$REPO/.agents/scripts/tests"
cd "$REPO" || exit 1
git init -q -b main . && git config user.email t@example.com && git config user.name t

printf 'export const a = 1;\n' >"$PLUGIN/mod-a.mjs"
printf 'import { a } from "./mod-a.mjs";\nexport const b = a;\n' >"$PLUGIN/mod-b.mjs"
printf 'import test from "node:test";\nimport { b } from "../mod-b.mjs";\ntest("b", () => { if (b !== 1) throw new Error("x"); });\n' >"$PLUGIN/tests/test-b.mjs"
printf 'export const r = 1;\n' >.agents/scripts/route.mjs
printf 'import test from "node:test";\nimport { r } from "../route.mjs";\ntest("r", () => { if (r !== 1) throw new Error("x"); });\n' >.agents/scripts/tests/test-route.mjs
printf '#!/usr/bin/env bash\n# uses tool.sh\nexit 0\n' >.agents/scripts/tests/test-tool.sh
printf '#!/usr/bin/env bash\necho tool\n' >.agents/scripts/tool.sh
git add -A && git commit -q -m base

# Transitive: changing mod-a.mjs selects test-b.mjs via mod-b.mjs (hop 2).
printf 'export const a = 1; // changed\n' >"$PLUGIN/mod-a.mjs"
out="$(bash "$HELPER" list --base HEAD 2>/dev/null)"
check "plugin transitive import" "$PLUGIN/tests/test-b.mjs" "$out"
out="$(bash "$HELPER" list --base HEAD --max-hops 1 2>/dev/null)"
check "max-hops bounds import edges" "" "$out"
git checkout -q -- .

# Script module selects script suite only.
printf 'export const r = 1; // changed\n' >.agents/scripts/route.mjs
out="$(bash "$HELPER" list --base HEAD 2>/dev/null)"
check "script module" ".agents/scripts/tests/test-route.mjs" "$out"
out="$(bash "$HELPER" run --base HEAD 2>/dev/null)"
check "node suite passes" ".agents/scripts/tests/test-route.mjs	0	-	pass" "$(printf '%s\n' "$out" | sed -n 2p)"

# Regression vs pre-existing classification.
printf 'export const r = 2;\n' >.agents/scripts/route.mjs
out="$(bash "$HELPER" run --base HEAD --retries 0 2>/dev/null)"
check "node regression" "regression" "$(printf '%s\n' "$out" | sed -n 2p | cut -f4)"
git checkout -q -- .

# Shell-only change never selects Node suites.
printf '#!/usr/bin/env bash\necho tool2\n' >.agents/scripts/tool.sh
out="$(bash "$HELPER" list --base HEAD 2>/dev/null)"
check "shell-only selection" ".agents/scripts/tests/test-tool.sh" "$out"
git checkout -q -- .

printf '%d passed, %d failed\n' "$PASS" "$FAIL"
[[ "$FAIL" -eq 0 ]]
