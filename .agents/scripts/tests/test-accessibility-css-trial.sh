#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
#
# Regression tests for accessibility-audit-helper.sh css-trial (GH#42644):
# - CLI usage, option validation, URL scheme validation, missing CSS file handling
# - Hermetic Node mock suite (runs even without browser binaries): fresh contexts,
#   reducedMotion, freeze+candidate addStyleTag, axe rule scoping, pngjs pixel diff,
#   byte-compare fallback, --css file input, and --urls-file serial multi-URL runs
# - Real headless Chromium + @axe-core/playwright integration suite against a local
#   loopback fixture (runs whenever Playwright + @axe-core/playwright are installed)

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
HELPER="${SCRIPT_DIR}/../accessibility-audit-helper.sh"
RUNNER="${SCRIPT_DIR}/../accessibility/playwright-css-trial.mjs"
PW_RUNTIME="${SCRIPT_DIR}/../playwright-runtime.mjs"

PASS=0
FAIL=0
SKIP=0

TMP_DIR=$(mktemp -d "${TMPDIR:-/tmp}/test-accessibility-css-trial.XXXXXX")
SERVER_PID=""

cleanup() {
	if [[ -n "$SERVER_PID" ]]; then
		kill "$SERVER_PID" 2>/dev/null || true
		wait "$SERVER_PID" 2>/dev/null || true
	fi
	rm -rf "$TMP_DIR"
	return 0
}
trap cleanup EXIT

pass() {
	local msg="$1"
	echo "PASS: $msg"
	PASS=$((PASS + 1))
	return 0
}

fail() {
	local msg="$1"
	echo "FAIL: $msg" >&2
	FAIL=$((FAIL + 1))
	return 0
}

skip() {
	local msg="$1"
	echo "SKIP: $msg"
	SKIP=$((SKIP + 1))
	return 0
}

assert_contains() {
	local haystack="$1"
	local needle="$2"
	local label="$3"
	if [[ "$haystack" == *"$needle"* ]]; then
		pass "$label"
	else
		fail "$label (expected substring: $needle)"
		echo "  actual: $haystack" >&2
	fi
	return 0
}

assert_not_contains() {
	local haystack="$1"
	local needle="$2"
	local label="$3"
	if [[ "$haystack" != *"$needle"* ]]; then
		pass "$label"
	else
		fail "$label (did not expect substring: $needle)"
		echo "  actual: $haystack" >&2
	fi
	return 0
}

# =============================================================================
# 1. CLI & wrapper validation (always runs)
# =============================================================================

if node --check "$RUNNER" 2>/dev/null; then
	pass "playwright-css-trial.mjs passes node --check"
else
	fail "playwright-css-trial.mjs syntax check failed"
fi

help_out=$(bash "$HELPER" help 2>&1)
assert_contains "$help_out" "css-trial" "help lists css-trial subcommand"

status_out=$(bash "$HELPER" status 2>&1)
assert_contains "$status_out" "@axe-core/pw:" "status reports @axe-core/playwright availability"

set +e
no_args_out=$(bash "$HELPER" css-trial 2>&1)
no_args_rc=$?
set -e
if [[ "$no_args_rc" -ne 0 ]]; then
	pass "css-trial with no arguments exits non-zero"
else
	fail "css-trial with no arguments should exit non-zero"
fi
assert_contains "$no_args_out" "css-trial" "no-args error prints usage"

trial_help=$(bash "$HELPER" css-trial --help 2>&1)
assert_contains "$trial_help" "--rules" "css-trial --help documents --rules"
assert_contains "$trial_help" "--shot" "css-trial --help documents --shot"
assert_contains "$trial_help" "--urls-file" "css-trial --help documents --urls-file"

set +e
bad_scheme_out=$(bash "$HELPER" css-trial --rules target-size --css 'html{}' 'javascript:alert(1)' 2>&1)
bad_scheme_rc=$?
set -e
if [[ "$bad_scheme_rc" -ne 0 ]]; then
	pass "css-trial rejects javascript: URL scheme"
else
	fail "css-trial should reject javascript: URL scheme"
fi
assert_contains "$bad_scheme_out" "Unsupported URL scheme" "unsafe scheme error is explicit"

set +e
missing_css_out=$(bash "$HELPER" css-trial --rules target-size --css "${TMP_DIR}/does-not-exist.css" 'https://example.com' 2>&1)
missing_css_rc=$?
set -e
if [[ "$missing_css_rc" -ne 0 ]]; then
	pass "css-trial fails when --css points to a missing .css file"
else
	fail "css-trial should fail for missing .css file"
fi
assert_contains "$missing_css_out" "CSS file not found" "missing .css file error is explicit"

set +e
missing_css_val_out=$(bash "$HELPER" css-trial --rules target-size --css --json 'https://example.com' 2>&1)
missing_css_val_rc=$?
set -e
if [[ "$missing_css_val_rc" -ne 0 ]]; then
	pass "css-trial rejects --css followed immediately by --json"
else
	fail "css-trial should reject --css followed immediately by --json"
fi
assert_contains "$missing_css_val_out" "--css requires a value" "missing --css operand error is explicit"

# =============================================================================
# 2. Hermetic Node mock suite (verifies paired-run mechanics without browsers)
# =============================================================================

MOCK_DIR="${TMP_DIR}/mocks"
mkdir -p "$MOCK_DIR"

cat >"${MOCK_DIR}/mock-playwright.mjs" <<'EOF'
import { writeFileSync } from 'node:fs';

const state = { contexts: [] };

export const chromium = {
  executablePath() {
    return '';
  },
  async launch() {
    return {
      async newContext(opts) {
        const ctxRecord = { opts, styles: [], closed: false };
        state.contexts.push(ctxRecord);
        return {
          async newPage() {
            return {
              _ctxRecord: ctxRecord,
              async goto(url) {
                ctxRecord.url = url;
              },
              async addStyleTag({ content }) {
                ctxRecord.styles.push(content);
              },
              async waitForLoadState() {},
              async evaluate() {},
              locator(selector) {
                return {
                  first() {
                    return {
                      async count() {
                        return selector === '#missing' ? 0 : 1;
                      },
                      async evaluate() {
                        const hasCandidate = ctxRecord.styles.length > 1;
                        const candidate = ctxRecord.styles[1] || '';
                        const isInlineBlock = candidate.includes('inline-block');
                        const isColor = candidate.includes('#cc0000');
                        return {
                          rect: { x: 10, y: 20, width: isInlineBlock ? 28 : 12, height: isInlineBlock ? 28 : 14 },
                          styles: {
                            display: isInlineBlock ? 'inline-block' : 'inline',
                            position: 'static',
                            zIndex: 'auto',
                            color: hasCandidate && isColor ? 'rgb(204, 0, 0)' : 'rgb(17, 17, 17)',
                            backgroundColor: 'rgba(0, 0, 0, 0)',
                            fontSize: '12px',
                            lineHeight: '14px',
                            padding: '0px',
                            margin: '0px',
                            width: isInlineBlock ? '28px' : 'auto',
                            height: isInlineBlock ? '28px' : 'auto',
                          },
                        };
                      },
                      async screenshot({ path }) {
                        const candidate = ctxRecord.styles[1] || '';
                        const tag = candidate.includes('#cc0000') ? 'DIFF' : 'SAME';
                        writeFileSync(path, Buffer.from(`MOCKPNG:${tag}`));
                      },
                    };
                  },
                };
              },
            };
          },
          async close() {
            ctxRecord.closed = true;
          },
        };
      },
      async close() {},
    };
  },
};
EOF

cat >"${MOCK_DIR}/mock-axe.mjs" <<'EOF'
export class AxeBuilder {
  constructor({ page }) {
    this.page = page;
    this.rules = [];
  }
  withRules(rules) {
    this.rules = rules;
    return this;
  }
  async analyze() {
    const candidate = this.page._ctxRecord.styles[1] || '';
    const cleared = candidate.includes('inline-block');
    const violations = [];
    if (this.rules.includes('target-size') && !cleared) {
      violations.push({ id: 'target-size', nodes: [{ target: ['#tiny-a'] }, { target: ['#tiny-b'] }] });
    }
    return { violations, incomplete: [] };
  }
}
EOF

cat >"${MOCK_DIR}/mock-pngjs.mjs" <<'EOF'
export const PNG = {
  sync: {
    read(buf) {
      const text = buf.toString('utf8');
      const isDiff = text.includes('DIFF');
      // 2x1 RGBA buffer; second pixel differs when DIFF
      const data = isDiff
        ? Buffer.from([10, 10, 10, 255, 204, 0, 0, 255])
        : Buffer.from([10, 10, 10, 255, 17, 17, 17, 255]);
      return { width: 2, height: 1, data };
    },
  },
};
EOF

# 2a. Mock no-op CSS with pngjs -> identical, unchanged axe nodes
mock_noop_out=$(
	AIDEVOPS_PLAYWRIGHT_MODULE="${MOCK_DIR}/mock-playwright.mjs" \
		AIDEVOPS_AXE_PLAYWRIGHT_MODULE="${MOCK_DIR}/mock-axe.mjs" \
		AIDEVOPS_PNGJS_MODULE="${MOCK_DIR}/mock-pngjs.mjs" \
		bash "$HELPER" css-trial --width 390 --rules target-size --css 'html{}' \
		--probe '#tiny-a' --shot '#header' --out "${TMP_DIR}/mock-noop" --delay 0 \
		'https://example.test/page' 2>&1
)
assert_contains "$mock_noop_out" "violations 2 -> 2" "mock no-op preserves axe violation count"
assert_contains "$mock_noop_out" "shot (#header): identical" "mock no-op reports identical screenshot"

# 2b. Mock color change with pngjs -> exact '1 px differ'
mock_pngjs_diff=$(
	AIDEVOPS_PLAYWRIGHT_MODULE="${MOCK_DIR}/mock-playwright.mjs" \
		AIDEVOPS_AXE_PLAYWRIGHT_MODULE="${MOCK_DIR}/mock-axe.mjs" \
		AIDEVOPS_PNGJS_MODULE="${MOCK_DIR}/mock-pngjs.mjs" \
		bash "$HELPER" css-trial --width 390 --rules color-contrast --css '#hero{color:#cc0000}' \
		--probe '#hero' --shot '#header' --out "${TMP_DIR}/mock-pngjs-diff" --delay 0 \
		'https://example.test/page' 2>&1
)
assert_contains "$mock_pngjs_diff" "shot (#header): 1 px differ" "mock color change with pngjs reports N px differ"

cat >"${MOCK_DIR}/mock-no-pngjs.mjs" <<'EOF'
export const unavailable = true;
EOF

# 2c. Mock color change WITHOUT pngjs -> byte compare fallback (no fabricated pixel count)
mock_byte_diff=$(
	AIDEVOPS_PLAYWRIGHT_MODULE="${MOCK_DIR}/mock-playwright.mjs" \
		AIDEVOPS_AXE_PLAYWRIGHT_MODULE="${MOCK_DIR}/mock-axe.mjs" \
		AIDEVOPS_PNGJS_MODULE="${MOCK_DIR}/mock-no-pngjs.mjs" \
		AIDEVOPS_PLAYWRIGHT_RUNTIME_DIR="${TMP_DIR}/empty-runtime" \
		bash "$HELPER" css-trial --width 390 --rules color-contrast --css '#hero{color:#cc0000}' \
		--probe '#hero' --shot '#header' --out "${TMP_DIR}/mock-byte-diff" --delay 0 \
		'https://example.test/page' 2>&1
)
assert_contains "$mock_byte_diff" "differs (byte compare)" "mock color change without pngjs falls back to byte compare"

# 2d. Mock CSS file + --urls-file multi-URL JSON output
printf '.tight-bar a { display: inline-block; }\n' >"${TMP_DIR}/fix.css"
printf '# comment line\n\nhttps://example.test/one\nhttps://example.test/two\n' >"${TMP_DIR}/urls.txt"
mock_multi_json=$(
	AIDEVOPS_PLAYWRIGHT_MODULE="${MOCK_DIR}/mock-playwright.mjs" \
		AIDEVOPS_AXE_PLAYWRIGHT_MODULE="${MOCK_DIR}/mock-axe.mjs" \
		AIDEVOPS_PNGJS_MODULE="${MOCK_DIR}/mock-pngjs.mjs" \
		bash "$HELPER" css-trial --width 390 --rules target-size --css "${TMP_DIR}/fix.css" \
		--probe '#tiny-a' --shot '#header' --out "${TMP_DIR}/mock-multi" --delay 0 \
		--urls-file "${TMP_DIR}/urls.txt" --json
)
if echo "$mock_multi_json" | node -e '
  const data = JSON.parse(require("node:fs").readFileSync(0, "utf8"));
  if (!Array.isArray(data.results) || data.results.length !== 2) process.exit(1);
  for (const r of data.results) {
    if (r.before.axe.violations !== 2 || r.after.axe.violations !== 0) process.exit(1);
    if (!r.diff || r.diff.identical !== true) process.exit(1);
  }
'; then
	pass "mock --css <file> + --urls-file clears target-size on 2 URLs with per-URL PNGs"
else
	fail "mock --css <file> + --urls-file JSON validation failed"
fi

if [[ -f "${TMP_DIR}/mock-multi/01-example-test-one/before.png" && -f "${TMP_DIR}/mock-multi/02-example-test-two/after.png" ]]; then
	pass "multi-URL mode writes separate before/after PNGs per URL subdirectory"
else
	fail "multi-URL mode missing expected per-URL PNG files"
fi

# =============================================================================
# 3. Real Playwright + @axe-core/playwright integration suite (local HTTP fixture)
# =============================================================================

runtime_ready=0
if node "$PW_RUNTIME" runtime-check 2>/dev/null | node -e '
  const st = JSON.parse(require("node:fs").readFileSync(0, "utf8"));
  process.exit(st.ready && st.axe && st.axe.importable ? 0 : 1);
' 2>/dev/null; then
	runtime_ready=1
fi

if [[ "$runtime_ready" -eq 0 ]]; then
	skip "Playwright + @axe-core/playwright not installed locally; skipping real browser integration tests"
else
	SITE_DIR="${TMP_DIR}/site"
	mkdir -p "$SITE_DIR"
	cat >"${SITE_DIR}/index.html" <<'EOF'
<!DOCTYPE html>
<html lang="en">
<head>
  <meta charset="utf-8">
  <title>CSS Trial Fixture</title>
  <style>
    body { margin: 0; padding: 24px; background: #ffffff; color: #111111; font-family: Arial, sans-serif; }
    #header { padding: 12px; background: #f5f5f5; width: 320px; }
    .tight-bar { line-height: 24px; }
    .tight-bar a { font-size: 12px; color: #111111; text-decoration: none; }
    #hero-text { color: #222222; font-size: 18px; margin-top: 12px; }
  </style>
</head>
<body>
  <main>
    <header id="header">
      <div class="tight-bar"><a id="tiny-a" rel="bookmark" href="#a">A</a><a id="tiny-b" href="#b">B</a></div>
      <p id="hero-text">Contrast and visual neutrality probe text</p>
    </header>
  </main>
</body>
</html>
EOF

	PORT=$(python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1",0)); print(s.getsockname()[1]); s.close()')
	python3 -m http.server "$PORT" --bind 127.0.0.1 --directory "$SITE_DIR" >/dev/null 2>&1 &
	SERVER_PID=$!

	# Wait briefly for loopback server to accept connections
	python3 -c '
import socket, sys, time
port = int(sys.argv[1])
for _ in range(50):
    try:
        with socket.create_connection(("127.0.0.1", port), timeout=0.2):
            sys.exit(0)
    except OSError:
        time.sleep(0.05)
sys.exit(1)
' "$PORT"

	FIXTURE_URL="http://127.0.0.1:${PORT}/index.html"

	# 3a. No-op CSS (html{}) -> identical screenshot and unchanged target-size nodes
	live_noop=$(
		bash "$HELPER" css-trial --width 390 --rules target-size --css 'html{}' \
			--probe '#tiny-a' --shot '#header' --out "${TMP_DIR}/live-noop" --delay 0 \
			--json "$FIXTURE_URL"
	)
	if echo "$live_noop" | node -e '
	  const data = JSON.parse(require("node:fs").readFileSync(0, "utf8"));
	  const r = data.results[0];
	  if (r.before.axe.violations < 1) process.exit(1);
	  if (r.before.axe.violations !== r.after.axe.violations) process.exit(1);
	  if (!r.diff || r.diff.identical !== true) process.exit(1);
	'; then
		pass "live browser: no-op html{} reports identical screenshot and unchanged target-size nodes"
	else
		fail "live browser: no-op html{} assertions failed"
		echo "$live_noop" >&2
	fi

	# 3b. Color-changing CSS -> reports visual difference
	live_color=$(
		bash "$HELPER" css-trial --width 390 --rules color-contrast \
			--css '#hero-text{color:#cc0000!important}' \
			--probe '#hero-text' --shot '#header' --out "${TMP_DIR}/live-color" --delay 0 \
			"$FIXTURE_URL"
	)
	assert_not_contains "$live_color" "shot (#header): identical" "live browser: color change does not report identical"
	assert_contains "$live_color" "color=rgb(204, 0, 0)" "live browser: probe captures changed computed color"

	# 3c. Enlarging inline links -> clears target-size violations
	live_fix=$(
		bash "$HELPER" css-trial --width 390 --rules target-size \
			--css '.tight-bar a{display:inline-block;min-width:24px;min-height:24px;line-height:24px;text-align:center;}' \
			--probe '#tiny-a' --shot '#header' --out "${TMP_DIR}/live-fix" --delay 0 \
			--json "$FIXTURE_URL"
	)
	if echo "$live_fix" | node -e '
	  const data = JSON.parse(require("node:fs").readFileSync(0, "utf8"));
	  const r = data.results[0];
	  if (r.before.axe.violations < 1) process.exit(1);
	  if (r.after.axe.violations !== 0) process.exit(1);
	  if (r.after.probe.styles.display !== "inline-block") process.exit(1);
	  if (r.after.probe.rect.height < 24 || r.after.probe.rect.width < 24) process.exit(1);
	'; then
		pass "live browser: display:inline-block + 24px target clears axe target-size violations"
	else
		fail "live browser: target-size fix assertions failed"
		echo "$live_fix" >&2
	fi
fi

echo ""
echo "Results: ${PASS} passed, ${FAIL} failed, ${SKIP} skipped"
if [[ "$FAIL" -gt 0 ]]; then
	exit 1
fi
exit 0
