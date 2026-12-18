#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)" || exit
HELPER="${SCRIPT_DIR}/../browser-qa-helper.sh"
PLAYWRIGHT_RUNTIME="${SCRIPT_DIR}/../playwright-runtime.mjs"
JOURNEY_RUNNER="${SCRIPT_DIR}/../browser-qa-journey.mjs"

readonly TEST_RED='\033[0;31m'
readonly TEST_GREEN='\033[0;32m'
readonly TEST_RESET='\033[0m'

TESTS_RUN=0
TESTS_PASSED=0
TESTS_FAILED=0

print_result() {
	local test_name="$1"
	local result="$2"
	local message="${3:-}"

	TESTS_RUN=$((TESTS_RUN + 1))
	if [[ "$result" -eq 0 ]]; then
		echo -e "${TEST_GREEN}PASS${TEST_RESET} ${test_name}"
		TESTS_PASSED=$((TESTS_PASSED + 1))
		return 0
	fi

	echo -e "${TEST_RED}FAIL${TEST_RESET} ${test_name}"
	if [[ -n "$message" ]]; then
		echo "       ${message}"
	fi
	TESTS_FAILED=$((TESTS_FAILED + 1))
	return 0
}

test_resolve_default_max_dim() {
	local value
	value=$(resolve_max_image_dim "")
	if [[ "$value" == "4000" ]]; then
		print_result "resolve default max dimension" 0
	else
		print_result "resolve default max dimension" 1 "expected 4000, got ${value}"
	fi
	return 0
}

test_resolve_invalid_max_dim_falls_back() {
	local value
	value=$(resolve_max_image_dim "not-a-number")
	if [[ "$value" == "4000" ]]; then
		print_result "invalid max dimension falls back to default" 0
	else
		print_result "invalid max dimension falls back to default" 1 "expected 4000, got ${value}"
	fi
	return 0
}

test_resolve_clamps_to_anthropic_limit() {
	local value
	value=$(resolve_max_image_dim "12000")
	if [[ "$value" == "8000" ]]; then
		print_result "max dimension clamps to Anthropic limit" 0
	else
		print_result "max dimension clamps to Anthropic limit" 1 "expected 8000, got ${value}"
	fi
	return 0
}

# Write a minimal PNG signature + IHDR header. Args: $1=path $2=width-bytes $3=height-bytes (octal escapes).
_write_png_header() {
	local path="$1"
	local width_bytes="$2"
	local height_bytes="$3"
	# shellcheck disable=SC2059 # octal escapes are the intended format input
	printf "\\211PNG\\r\\n\\032\\n\\000\\000\\000\\015IHDR${width_bytes}${height_bytes}\\010\\006\\000\\000\\000" >"$path"
	return 0
}

# GH#39031: run the real guardrail with a PATH that has od/tr but no sips/magick.
_guardrail_without_resize_tool() {
	local tmp_dir="$1"
	local max_dim="$2"
	local original_path="$PATH"
	local tool="" rc=0
	mkdir -p "${tmp_dir}/bin"
	for tool in od tr; do
		[[ -e "${tmp_dir}/bin/${tool}" ]] || ln -s "$(command -v "$tool")" "${tmp_dir}/bin/${tool}"
	done
	PATH="${tmp_dir}/bin"
	enforce_screenshot_size_guardrails "$tmp_dir" "$max_dim" >/dev/null 2>&1 || rc=$?
	PATH="$original_path"
	return "$rc"
}

test_guardrail_without_resize_tool() {
	local tmp_dir result=0
	tmp_dir=$(mktemp -d)
	_write_png_header "${tmp_dir}/fits.png" '\000\000\005\240' '\000\000\003\204'
	[[ "$(_png_header_dimensions "${tmp_dir}/fits.png")" == "1440 900" ]] || result=1
	_guardrail_without_resize_tool "$tmp_dir" 1568 || result=1
	print_result "guardrail passes a fitting PNG without sips or magick" "$result"

	result=0
	if _guardrail_without_resize_tool "$tmp_dir" 800; then result=1; fi
	print_result "guardrail fails when a resize is needed and no tool exists" "$result"

	result=0
	rm -f "${tmp_dir}/fits.png"
	printf 'not a png' >"${tmp_dir}/broken.png"
	if _guardrail_without_resize_tool "$tmp_dir" 1568; then result=1; fi
	print_result "guardrail fails on an unreadable PNG header without a tool" "$result"

	rm -rf "$tmp_dir"
	return 0
}

test_screenshot_file_stem() {
	local script_dir result=0
	script_dir=$(mktemp -d)
	_generate_screenshot_script "${script_dir}/screenshot.mjs" "$(js_escape_string "http://127.0.0.1:8080")" \
		"{name:'desktop',width:1440,height:900}" "'/'" "$script_dir" 30000 false true
	node --check "${script_dir}/screenshot.mjs" || result=1
	node - "${script_dir}/screenshot.mjs" <<'JS' || result=1
const fs = require('node:fs');
const assert = require('node:assert/strict');
const { createHash } = require('node:crypto');
const source = fs.readFileSync(process.argv[2], 'utf8');
const body = source.slice(source.indexOf('function fileStem('), source.indexOf('\n}\n', source.indexOf('function fileStem(')) + 2);
const fileStem = new Function('createHash', `${body}\nreturn fileStem;`)(createHash);
assert.equal(fileStem('/'), 'index');
assert.equal(fileStem('/about/team'), 'about_team');
const longA = fileStem(`/?q=${'x'.repeat(1500)}`);
const longB = fileStem(`/?q=${'x'.repeat(1500)}y`);
for (const stem of [longA, longB, fileStem('/search?q=a b&c=%20')]) {
  assert.match(stem, /^[A-Za-z0-9._-]+$/);
  assert.ok(Buffer.byteLength(stem) <= 89, stem);
}
assert.notEqual(longA, longB);
assert.equal(fileStem('/search?q=1'), fileStem('/search?q=1'));
JS
	rm -rf "$script_dir"
	print_result "screenshot filenames are safe, bounded and distinct" "$result"
	return 0
}

test_guardrail_resizes_oversized_images() {
	local tmp_dir original_path
	tmp_dir=$(mktemp -d)
	mkdir -p "${tmp_dir}/bin"
	touch "${tmp_dir}/bin/magick"
	chmod +x "${tmp_dir}/bin/magick"
	original_path="$PATH"
	PATH="${tmp_dir}/bin:${PATH}"
	touch "${tmp_dir}/small.png"
	touch "${tmp_dir}/large.png"

	get_image_dimensions() {
		local image_path="$1"
		case "$(basename "$image_path")" in
		small.png) echo "1200x900" ;;
		large.png)
			if [[ -f "${image_path}.resized" ]]; then
				echo "4000x2500"
			else
				echo "9000x5000"
			fi
			;;
		*) return 1 ;;
		esac
		return 0
	}

	resize_image_to_max_dim() {
		local image_path="$1"
		local max_dim="$2"
		if [[ "$max_dim" != "4000" ]]; then
			return 1
		fi
		touch "${image_path}.resized"
		return 0
	}

	if enforce_screenshot_size_guardrails "$tmp_dir" "4000"; then
		print_result "guardrail resizes oversized screenshots" 0
	else
		print_result "guardrail resizes oversized screenshots" 1 "expected enforcement success"
	fi

	rm -rf "$tmp_dir"
	PATH="$original_path"
	return 0
}

test_guardrail_fails_hard_limit_violation() {
	local tmp_dir original_path
	tmp_dir=$(mktemp -d)
	mkdir -p "${tmp_dir}/bin"
	touch "${tmp_dir}/bin/magick"
	chmod +x "${tmp_dir}/bin/magick"
	original_path="$PATH"
	PATH="${tmp_dir}/bin:${PATH}"
	touch "${tmp_dir}/too-large.png"

	get_image_dimensions() {
		local image_path="$1"
		if [[ "$(basename "$image_path")" == "too-large.png" ]]; then
			echo "9001x9001"
			return 0
		fi
		return 1
	}

	resize_image_to_max_dim() {
		local image_path="$1"
		local max_dim="$2"
		if [[ -z "$image_path" || -z "$max_dim" ]]; then
			return 1
		fi
		return 0
	}

	if enforce_screenshot_size_guardrails "$tmp_dir" "8000"; then
		print_result "guardrail fails when hard limit remains exceeded" 1 "expected failure for image > 8000px"
	else
		print_result "guardrail fails when hard limit remains exceeded" 0
	fi

	rm -rf "$tmp_dir"
	PATH="$original_path"
	return 0
}

test_stability_requires_url() {
	local output exit_code
	exit_code=0
	output=$(cmd_stability 2>&1) || exit_code=$?
	if [[ "$exit_code" -ne 0 ]] && grep -q "URL is required" <<<"$output"; then
		print_result "stability: missing --url returns error" 0
	else
		print_result "stability: missing --url returns error" 1 "expected non-zero exit with URL error, got exit=${exit_code}"
	fi
	return 0
}

test_stability_rejects_invalid_reloads() {
	local output exit_code
	exit_code=0
	output=$(cmd_stability --url "http://localhost:9999" --reloads "abc" 2>&1) || exit_code=$?
	if [[ "$exit_code" -ne 0 ]] && grep -q "positive integer" <<<"$output"; then
		print_result "stability: invalid --reloads rejected" 0
	else
		print_result "stability: invalid --reloads rejected" 1 "expected non-zero exit with integer error, got exit=${exit_code}"
	fi
	return 0
}

test_stability_rejects_zero_reloads() {
	local output exit_code
	exit_code=0
	output=$(cmd_stability --url "http://localhost:9999" --reloads "0" 2>&1) || exit_code=$?
	if [[ "$exit_code" -ne 0 ]] && grep -q "positive integer" <<<"$output"; then
		print_result "stability: zero --reloads rejected" 0
	else
		print_result "stability: zero --reloads rejected" 1 "expected non-zero exit with integer error, got exit=${exit_code}"
	fi
	return 0
}

test_stability_unknown_option_rejected() {
	local output exit_code
	exit_code=0
	output=$(cmd_stability --url "http://localhost:9999" --unknown-flag "val" 2>&1) || exit_code=$?
	if [[ "$exit_code" -ne 0 ]]; then
		print_result "stability: unknown option rejected" 0
	else
		print_result "stability: unknown option rejected" 1 "expected non-zero exit for unknown option"
	fi
	return 0
}

test_journey_requires_config_and_environment() {
	local output exit_code
	exit_code=0
	output=$(cmd_journey --config /definitely/missing.json --environment test 2>&1) || exit_code=$?
	if [[ "$exit_code" -ne 0 ]] && grep -q "requires an existing" <<<"$output"; then
		print_result "journey: missing config is rejected before browser launch" 0
	else
		print_result "journey: missing config is rejected before browser launch" 1 "expected missing config error, got exit=${exit_code}"
	fi
	return 0
}

test_journey_runner_syntax() {
	if node --check "$JOURNEY_RUNNER" >/dev/null 2>&1; then
		print_result "journey: runner has valid Node syntax" 0
	else
		print_result "journey: runner has valid Node syntax" 1 "node --check failed"
	fi
	return 0
}

test_stability_script_generation() {
	# t2997: node ESM requires exact .mjs extension; mktemp -d + fixed filename.
	local script_dir script_file
	script_dir=$(mktemp -d "${TMPDIR:-/tmp}/test-stability-XXXXXX")
	script_file="$script_dir/script.mjs"
	_generate_stability_script "$script_file" "http://localhost:3000" "'/'," "3" "30000" "500" "10000"
	local exit_code=$?
	if [[ "$exit_code" -eq 0 ]] && [[ -s "$script_file" ]]; then
		if grep -q "waitForNetworkQuiescence" "$script_file" && grep -q "domFingerprint" "$script_file"; then
			print_result "stability: script generation includes quiescence and fingerprint functions" 0
		else
			print_result "stability: script generation includes quiescence and fingerprint functions" 1 "missing expected JS functions"
		fi
	else
		print_result "stability: script generation produces non-empty file" 1 "exit=${exit_code} or empty file"
	fi
	rm -rf "$script_dir"
	return 0
}

test_format_stability_markdown_stable() {
	local json='{"summary":{"total":1,"stable":1,"unstable":0},"pages":[{"page":"/","reloads":3,"stable":true,"allLoadsOk":true,"stable_dom":true,"totalConsoleErrors":0,"totalNetworkErrors":0,"avgLoadMs":120,"baseFingerprint":null,"reloadResults":[]}]}'
	local output
	output=$(_format_stability_markdown "$json")
	if grep -q "Stability Test Report" <<<"$output" && grep -q "Pages tested" <<<"$output"; then
		print_result "stability: markdown format renders stable result" 0
	else
		print_result "stability: markdown format renders stable result" 1 "missing expected markdown sections"
	fi
	return 0
}

test_format_stability_markdown_unstable() {
	local json='{"summary":{"total":1,"stable":0,"unstable":1},"pages":[{"page":"/","reloads":3,"stable":false,"allLoadsOk":true,"stable_dom":false,"totalConsoleErrors":2,"totalNetworkErrors":0,"avgLoadMs":200,"baseFingerprint":null,"reloadResults":[]}]}'
	local output
	output=$(_format_stability_markdown "$json")
	if grep -q "Unstable Pages" <<<"$output"; then
		print_result "stability: markdown format renders unstable section" 0
	else
		print_result "stability: markdown format renders unstable section" 1 "missing Unstable Pages section"
	fi
	return 0
}

test_runtime_resolves_npx_cached_package() {
	local tmp_dir
	tmp_dir=$(mktemp -d)
	local fake_bin="${tmp_dir}/bin"
	local fake_modules="${tmp_dir}/cache/node_modules"
	local isolated_dir="${tmp_dir}/isolated"
	local browser_path="${tmp_dir}/chromium"
	local brave_path="${fake_bin}/brave"
	local brave_windows_path="${fake_bin}/brave.exe"
	mkdir -p "$fake_bin" "${fake_modules}/.bin" "${fake_modules}/playwright" "$isolated_dir"
	touch "$browser_path" "$brave_path" "$brave_windows_path"
	chmod +x "$brave_path" "$brave_windows_path"

	cat >"${fake_modules}/playwright/package.json" <<'JSON'
{"name":"playwright","type":"module","exports":"./index.mjs"}
JSON
	cat >"${fake_modules}/playwright/index.mjs" <<'JS'
export const chromium = { executablePath: () => process.env.FAKE_PLAYWRIGHT_BROWSER };
JS
	cat >"${fake_bin}/npx" <<'SH'
#!/usr/bin/env bash
set -euo pipefail
[[ "${1:-}" == "--no-install" ]] || exit 2
while [[ $# -gt 0 && "$1" != "node" ]]; do shift; done
[[ "${1:-}" == "node" ]] || exit 2
shift
export PATH="${FAKE_PLAYWRIGHT_MODULES}/.bin:${PATH}"
exec node "$@"
SH
	chmod +x "${fake_bin}/npx"

	local node_path
	node_path=$(command -v node)
	local direct_exit=0
	(
		cd "$isolated_dir" || exit 1
		PATH="${node_path%/*}:/usr/bin:/bin" node --input-type=module -e "import('playwright')"
	) >/dev/null 2>&1 || direct_exit=$?

	# Keep the framework-owned runtime prefix out of this npx-fallback case.
	export AIDEVOPS_PLAYWRIGHT_RUNTIME_DIR="${tmp_dir}/no-owned-runtime"
	local resolved=""
	resolved=$(
		AIDEVOPS_PLAYWRIGHT_MODULE="" \
			FAKE_PLAYWRIGHT_BROWSER="$browser_path" \
			FAKE_PLAYWRIGHT_MODULES="$fake_modules" \
			PATH="${fake_bin}:${node_path%/*}:/usr/bin:/bin" \
			node "$PLAYWRIGHT_RUNTIME" check
	) || true
	local brave_status=""
	brave_status=$(
		AIDEVOPS_PLAYWRIGHT_MODULE="${fake_modules}/playwright/index.mjs" \
			FAKE_PLAYWRIGHT_BROWSER="$browser_path" \
			PATH="${fake_bin}:${node_path%/*}:/usr/bin:/bin" \
			node "$PLAYWRIGHT_RUNTIME" status
	) || true
	local status_prefers_brave=0
	if node -e 'const s=JSON.parse(process.argv[1]); process.exit(s.browserBinaryAvailable && s.browserExecutable !== process.argv[2] && /(?:Brave Browser|brave(?:-browser)?(?:\.exe)?)$/.test(s.browserExecutable) ? 0 : 1)' "$brave_status" "$browser_path"; then
		status_prefers_brave=1
	fi

	rm -f "$browser_path"
	local missing_browser_status=""
	missing_browser_status=$(
		AIDEVOPS_PLAYWRIGHT_MODULE="" \
			AIDEVOPS_PLAYWRIGHT_BROWSER="chromium" \
			FAKE_PLAYWRIGHT_BROWSER="$browser_path" \
			FAKE_PLAYWRIGHT_MODULES="$fake_modules" \
			PATH="${fake_bin}:${node_path%/*}:/usr/bin:/bin" \
			node "$PLAYWRIGHT_RUNTIME" status
	) || true
	local status_distinguishes_browser=0
	if node -e 'const s=JSON.parse(process.argv[1]); process.exit(s.packageImportable && !s.browserBinaryAvailable ? 0 : 1)' "$missing_browser_status"; then
		status_distinguishes_browser=1
	fi

	if [[ "$direct_exit" -ne 0 && "$resolved" == *"${fake_modules}/playwright/index.mjs" && "$status_prefers_brave" -eq 1 && "$status_distinguishes_browser" -eq 1 && ! -e "${isolated_dir}/package.json" && ! -d "${isolated_dir}/node_modules" ]]; then
		print_result "runtime resolves npx cache and prefers Brave" 0
	else
		print_result "runtime resolves npx cache and prefers Brave" 1 "direct_exit=${direct_exit}, resolved=${resolved:-none}, brave_status=${brave_status:-none}, browser_status=${missing_browser_status:-none}"
	fi

	unset AIDEVOPS_PLAYWRIGHT_RUNTIME_DIR
	rm -rf "$tmp_dir"
	return 0
}

# GH#32589: real `npx --no-install` fails whenever the registry's latest
# version is not cached, so the setup-owned prefix must resolve without npx.
test_runtime_resolves_owned_prefix_without_npx() {
	local tmp_dir
	tmp_dir=$(mktemp -d)
	local fake_bin="${tmp_dir}/bin"
	local runtime_dir="${tmp_dir}/runtimes/playwright"
	local owned_pkg="${runtime_dir}/node_modules/playwright"
	local browser_path="${tmp_dir}/chromium"
	mkdir -p "$fake_bin" "$owned_pkg" "${tmp_dir}/isolated"
	touch "$browser_path"
	chmod +x "$browser_path"

	cat >"${owned_pkg}/package.json" <<'JSON'
{"name":"playwright","version":"9.9.9","type":"module","exports":"./index.mjs"}
JSON
	cat >"${owned_pkg}/index.mjs" <<'JS'
export const chromium = { executablePath: () => process.env.FAKE_PLAYWRIGHT_BROWSER };
JS
	printf '#!/usr/bin/env bash\nexit 1\n' >"${fake_bin}/npx"
	chmod +x "${fake_bin}/npx"

	local node_path
	node_path=$(command -v node)
	local runtime_env=(
		AIDEVOPS_PLAYWRIGHT_MODULE=""
		AIDEVOPS_PLAYWRIGHT_EXECUTABLE=""
		AIDEVOPS_PLAYWRIGHT_BROWSER="chromium"
		AIDEVOPS_PLAYWRIGHT_RUNTIME_DIR="$runtime_dir"
		FAKE_PLAYWRIGHT_BROWSER="$browser_path"
		PATH="${fake_bin}:${node_path%/*}:/usr/bin:/bin"
	)
	local resolved="" check_ok=0 stale_ok=0
	resolved=$(cd "${tmp_dir}/isolated" && env "${runtime_env[@]}" node "$PLAYWRIGHT_RUNTIME" check) || true
	if (cd "${tmp_dir}/isolated" && env "${runtime_env[@]}" AIDEVOPS_PLAYWRIGHT_VERSION="9.9.9" \
		node "$PLAYWRIGHT_RUNTIME" runtime-check >/dev/null); then
		check_ok=1
	fi
	if ! (cd "${tmp_dir}/isolated" && env "${runtime_env[@]}" AIDEVOPS_PLAYWRIGHT_VERSION="9.9.10" \
		node "$PLAYWRIGHT_RUNTIME" runtime-check >/dev/null); then
		stale_ok=1
	fi

	if [[ "$resolved" == *"${owned_pkg}/index.mjs" && "$check_ok" -eq 1 && "$stale_ok" -eq 1 ]]; then
		print_result "runtime resolves setup-owned prefix without npx" 0
	else
		print_result "runtime resolves setup-owned prefix without npx" 1 "resolved=${resolved:-none}, runtime_check=${check_ok}, stale_detected=${stale_ok}"
	fi

	# GH#36181: with bundled Chromium removed, a valid configured executable
	# satisfies readiness; unset, invalid or stale-pin cases do not.
	# GH#36325: clear the bundled-browser override and isolate persisted settings.
	local missing_env=("${runtime_env[@]}" FAKE_PLAYWRIGHT_BROWSER="${tmp_dir}/removed-chromium" AIDEVOPS_PLAYWRIGHT_VERSION="9.9.9" \
		AIDEVOPS_PLAYWRIGHT_BROWSER="" AIDEVOPS_SETTINGS_FILE="${tmp_dir}/no-settings.json")
	local configured_ok=0 unset_ok=0 invalid_ok=0 configured_stale_ok=0 configured_status=""
	if configured_status=$(cd "${tmp_dir}/isolated" && env "${missing_env[@]}" AIDEVOPS_PLAYWRIGHT_EXECUTABLE="$browser_path" \
		node "$PLAYWRIGHT_RUNTIME" runtime-check) &&
		[[ "$configured_status" == *"\"configuredExecutable\":\"${browser_path}\""* ]]; then
		configured_ok=1
	fi
	if ! (cd "${tmp_dir}/isolated" && env "${missing_env[@]}" node "$PLAYWRIGHT_RUNTIME" runtime-check >/dev/null); then
		unset_ok=1
	fi
	if ! (cd "${tmp_dir}/isolated" && env "${missing_env[@]}" AIDEVOPS_PLAYWRIGHT_EXECUTABLE="${tmp_dir}" \
		node "$PLAYWRIGHT_RUNTIME" runtime-check >/dev/null); then
		invalid_ok=1
	fi
	if ! (cd "${tmp_dir}/isolated" && env "${missing_env[@]}" AIDEVOPS_PLAYWRIGHT_EXECUTABLE="$browser_path" \
		AIDEVOPS_PLAYWRIGHT_VERSION="9.9.10" node "$PLAYWRIGHT_RUNTIME" runtime-check >/dev/null); then
		configured_stale_ok=1
	fi
	if [[ "$configured_ok" -eq 1 && "$unset_ok" -eq 1 && "$invalid_ok" -eq 1 && "$configured_stale_ok" -eq 1 ]]; then
		print_result "runtime-check accepts a valid configured executable" 0
	else
		print_result "runtime-check accepts a valid configured executable" 1 "configured=${configured_ok}, unset=${unset_ok}, invalid=${invalid_ok}, stale=${configured_stale_ok}"
	fi

	rm -rf "$tmp_dir"
	return 0
}

# GH#34425: execute URL resolution from every generated script, without a browser.
test_generated_page_urls() {
	local script_dir
	script_dir=$(mktemp -d)
	local base_url="https://example.com/dir/page?q=1/#section/"
	local safe_url
	safe_url=$(js_escape_string "$base_url")
	local pages_default generator
	local result=0
	for pages_default in true false; do
		for generator in screenshot screenshot-evidence smoke stability a11y; do
			local script_file="${script_dir}/${generator}.mjs"
			case "$generator" in
			screenshot) _generate_screenshot_script "$script_file" "$safe_url" "{name:'desktop',width:1440,height:900}" "'/'" "$script_dir" 30000 false "$pages_default" ;;
			screenshot-evidence)
				_generate_screenshot_script "$script_file" "$safe_url" "{name:'desktop',width:1440,height:900}" "'/'" "$script_dir" 30000 false "$pages_default" \
					"$(_build_schemes_js_array "light,dark")" "$(js_escape_string "[data-name='it\`s \$x']")" \
					"$(js_escape_string "${script_dir}/measure.js")" "$(js_escape_string "after")"
				;;
			smoke) _generate_smoke_script "$script_file" "$safe_url" "'/'" 30000 "$pages_default" ;;
			stability) _generate_stability_script "$script_file" "$safe_url" "'/'" 1 30000 500 10000 "$pages_default" ;;
			a11y) _generate_a11y_script "$script_file" "$safe_url" "'/'" "$pages_default" ;;
			esac
			node --check "$script_file" || result=1
			node - "$script_file" "$base_url" "$pages_default" <<'JS' || result=1
const fs = require('node:fs');
const vm = require('node:vm');
const assert = require('node:assert/strict');
const [file, base, useDefault] = process.argv.slice(2);
const prefix = fs.readFileSync(file, 'utf8').split('async function run()')[0]
  .replace(/^const playwrightImport = .*$/m, '')
  .replace(/^const \{ chromium \} = .*$/m, '');
const resolve = vm.runInNewContext(prefix + '\n(page) => resolvePageUrl(baseUrl, page, pagesDefault)', { URL });
const defaultExpected = useDefault === 'true';
for (const page of ['/', '/a', '/b', 'child', '?q=2', '#next', '/a?q=2#next']) {
  assert.equal(resolve(page), defaultExpected ? base : new URL(page, base).href);
}
JS
		done
	done
	rm -rf "$script_dir"
	print_result "generated scripts preserve default URLs and resolve explicit paths" "$result"
	return 0
}

test_frames_arguments() {
	local result=0 output
	output=$(cmd_frames --help) || result=1
	[[ "$output" == *"Frames-specific Options"* ]] || result=1
	if cmd_frames >/dev/null 2>&1; then result=1; fi
	if cmd_frames --url >/dev/null 2>&1; then result=1; fi
	if cmd_frames --url http://localhost --measure-file "$SCRIPT_DIR" >/dev/null 2>&1; then result=1; fi
	if cmd_frames --url http://localhost --measure-file "$HELPER" --format invalid >/dev/null 2>&1; then result=1; fi
	if cmd_frames --url http://localhost --measure-file "$HELPER" --no-after --after-selector body >/dev/null 2>&1; then result=1; fi
	if cmd_frames --unknown value >/dev/null 2>&1; then result=1; fi
	print_result "frames: help and argument validation" "$result"
	return 0
}

test_screenshot_format_and_scroll_to_miss() {
	local result=0 output="" script_dir=""
	local _ss_url _ss_pages _ss_pages_default _ss_viewports _ss_output_dir _ss_timeout
	local _ss_full_page _ss_max_dim _ss_color_schemes _ss_scroll_to _ss_measure_file _ss_label _ss_format

	_parse_screenshot_args --url http://127.0.0.1:3000 --pages / --format markdown || result=1
	[[ "$_ss_format" == "markdown" ]] || result=1
	_validate_screenshot_args || result=1

	output=$(cmd_screenshot --url http://127.0.0.1:3000 --pages / --format invalid 2>&1) && result=1
	[[ "$output" == *"json|markdown"* ]] || result=1

	local sample_json='[{"page":"/","viewport":"desktop","file":"/tmp/a.png","status":"ok","httpStatus":200,"consoleErrors":[],"scrollTo":"#missing","found":false,"scrollY":0},{"page":"/","viewport":"mobile","colorScheme":"dark","file":"/tmp/b.png","status":"ok","httpStatus":200,"consoleErrors":[],"scrollTo":"#hero","found":true,"scrollY":420}]'
	output=$(printf '%s\n' "$sample_json" | _format_screenshot_markdown) || result=1
	[[ "$output" == *"## Screenshot Capture Report"* ]] || result=1
	[[ "$output" == *"NOT FOUND: \`#missing\`"* ]] || result=1
	[[ "$output" == *"matched (y=420)"* ]] || result=1
	[[ "$output" == *"Warning: one or more \`--scroll-to\` targets were not found"* ]] || result=1

	script_dir=$(mktemp -d)
	_generate_screenshot_script "${script_dir}/screenshot.mjs" "$(js_escape_string "http://127.0.0.1:8080")" \
		"{name:'desktop',width:1440,height:900}" "'/'" "$script_dir" 30000 false true \
		"null" "$(js_escape_string "#does-not-exist")" "" ""
	node --check "${script_dir}/screenshot.mjs" || result=1
	node - "${script_dir}/screenshot.mjs" <<'JS' || result=1
const fs = require('node:fs');
const assert = require('node:assert/strict');
const source = fs.readFileSync(process.argv[2], 'utf8');
const start = source.indexOf('async function scrollToTarget(');
const end = source.indexOf('\n}\n', start) + 2;
const body = source.slice(start, end);
const warnings = [];
const scrollToTarget = new Function('scrollTo', 'settle', 'console', `${body}\nreturn scrollToTarget;`)(
  '#does-not-exist',
  async () => {},
  { error: (msg) => warnings.push(msg) },
);
(async () => {
  const page = {
    $: async () => null,
    evaluate: async () => 0,
  };
  const rec = { page: '/', viewport: 'desktop', colorScheme: 'dark' };
  await scrollToTarget(page, { inflight: 0 }, rec);
  assert.equal(rec.scrollTo, '#does-not-exist');
  assert.equal(rec.found, false);
  assert.equal(rec.scrollY, 0);
  assert.equal(warnings.length, 1);
  assert.match(warnings[0], /\[WARN\] --scroll-to selector not found on \/ \(desktop, dark\): #does-not-exist/);
})().catch((err) => { console.error(err); process.exit(1); });
JS
	rm -rf "$script_dir"
	print_result "screenshot: --format markdown and --scroll-to miss warning" "$result"
	return 0
}

main() {
	# Source after function declarations so helper functions are available here.
	# main() in helper is guarded and will not auto-run when sourced.
	# shellcheck source=../browser-qa-helper.sh
	source "$HELPER"

	echo "============================================="
	echo "  browser-qa-helper.sh guardrail tests"
	echo "============================================="

	test_resolve_default_max_dim
	test_resolve_invalid_max_dim_falls_back
	test_resolve_clamps_to_anthropic_limit
	# Before the stubbing tests below: these exercise the real image functions.
	test_guardrail_without_resize_tool
	test_screenshot_file_stem
	test_guardrail_resizes_oversized_images
	test_guardrail_fails_hard_limit_violation

	echo "============================================="
	echo "  browser-qa-helper.sh stability tests"
	echo "============================================="

	test_stability_requires_url
	test_stability_rejects_invalid_reloads
	test_stability_rejects_zero_reloads
	test_stability_unknown_option_rejected
	test_journey_requires_config_and_environment
	test_journey_runner_syntax
	test_frames_arguments
	test_screenshot_format_and_scroll_to_miss
	test_stability_script_generation
	test_generated_page_urls
	test_format_stability_markdown_stable
	test_format_stability_markdown_unstable
	test_runtime_resolves_npx_cached_package
	test_runtime_resolves_owned_prefix_without_npx

	echo "============================================="
	echo "  Results: ${TESTS_PASSED}/${TESTS_RUN} passed, ${TESTS_FAILED} failed"
	echo "============================================="

	if [[ "$TESTS_FAILED" -gt 0 ]]; then
		exit 1
	fi
	return 0
}

main "$@"
