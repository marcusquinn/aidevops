#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Marcus Quinn
# Regression tests for OPENCODE_DISABLE_FILEWATCHER in headless V2 workers,
# sandboxes, and canary probes (GH#43493).

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

PASS=0
FAIL=0
SANDBOX=$(mktemp -d)
trap 'rm -rf "$SANDBOX"' EXIT

_pass() {
	PASS=$((PASS + 1))
	printf '  PASS: %s\n' "$1"
	return 0
}

_fail() {
	FAIL=$((FAIL + 1))
	printf '  FAIL: %s\n' "$1" >&2
	return 0
}

# 1. _invoke_opencode_disable_filewatcher sets =1 on V2, leaves unset on V1, honors caller override
fw_res=$(
	bash -c '
	set -euo pipefail
	source "'"${SCRIPT_DIR}"'/headless-runtime-helper.sh" >/dev/null

	_headless_opencode_profile_is_v2() { return 0; }
	unset OPENCODE_DISABLE_FILEWATCHER
	_invoke_opencode_disable_filewatcher
	v2_default="${OPENCODE_DISABLE_FILEWATCHER:-unset}"

	export OPENCODE_DISABLE_FILEWATCHER=0
	_invoke_opencode_disable_filewatcher
	v2_override="${OPENCODE_DISABLE_FILEWATCHER:-unset}"

	_headless_opencode_profile_is_v2() { return 1; }
	unset OPENCODE_DISABLE_FILEWATCHER
	_invoke_opencode_disable_filewatcher
	v1_default="${OPENCODE_DISABLE_FILEWATCHER:-unset}"

	printf "%s|%s|%s\n" "$v2_default" "$v2_override" "$v1_default"
'
)
if [[ "$fw_res" == "1|0|unset" ]]; then
	_pass "_invoke_opencode_disable_filewatcher sets =1 on V2, respects caller override, and leaves V1 unchanged"
else
	_fail "_invoke_opencode_disable_filewatcher mismatch: '$fw_res'"
fi

# 2. build_sandbox_passthrough_csv passes OPENCODE_DISABLE_FILEWATCHER for trusted, private, triage, and model-replay
csv_res=$(
	bash -c '
	set -euo pipefail
	source "'"${SCRIPT_DIR}"'/headless-runtime-helper.sh" >/dev/null
	export OPENCODE_DISABLE_FILEWATCHER=1

	c_worker=$(AIDEVOPS_PRIVATE_WORKLOAD=0 build_sandbox_passthrough_csv "openai" "worker")
	c_private=$(AIDEVOPS_PRIVATE_WORKLOAD=1 build_sandbox_passthrough_csv "openai" "triage")
	c_triage=$(AIDEVOPS_PRIVATE_WORKLOAD=0 build_sandbox_passthrough_csv "openai" "triage")
	c_replay=$(AIDEVOPS_PRIVATE_WORKLOAD=0 build_sandbox_passthrough_csv "openai" "model-replay")

	ok=0
	for csv in "$c_worker" "$c_private" "$c_triage" "$c_replay"; do
		[[ ",${csv}," == *",OPENCODE_DISABLE_FILEWATCHER,"* ]] && ok=$((ok + 1))
	done
	printf "%s\n" "$ok"
'
)
if [[ "$csv_res" == "4" ]]; then
	_pass "build_sandbox_passthrough_csv passes OPENCODE_DISABLE_FILEWATCHER across worker, private, triage, and model-replay"
else
	_fail "build_sandbox_passthrough_csv mismatch: ok=$csv_res"
fi

# 3. _execute_canary_probe sets OPENCODE_DISABLE_FILEWATCHER=1 on V2 and honors caller override
mock_bin="${SANDBOX}/mock-opencode2"
cat >"$mock_bin" <<'EOF'
#!/usr/bin/env bash
printf 'FW=%s\n' "${OPENCODE_DISABLE_FILEWATCHER:-unset}"
EOF
chmod +x "$mock_bin"

canary_res=$(
	bash -c '
	set -euo pipefail
	source "'"${SCRIPT_DIR}"'/headless-runtime-helper.sh" >/dev/null
	_headless_opencode_profile_is_v2() { return 0; }
	CANARY_TIMEOUT_SECONDS=15
	cfg="'"${SANDBOX}"'/cfg"
	dat="'"${SANDBOX}"'/dat"
	mkdir -p "$cfg" "$dat"

	unset OPENCODE_DISABLE_FILEWATCHER
	out1="'"${SANDBOX}"'/out1.txt"
	_execute_canary_probe "'"${mock_bin}"'" "anthropic/claude-sonnet-5-6" "$out1" "$cfg" "$dat"
	r1=$(<"$out1")

	export OPENCODE_DISABLE_FILEWATCHER=0
	out2="'"${SANDBOX}"'/out2.txt"
	_execute_canary_probe "'"${mock_bin}"'" "anthropic/claude-sonnet-5-6" "$out2" "$cfg" "$dat"
	r2=$(<"$out2")

	printf "%s|%s\n" "$r1" "$r2"
'
)
if [[ "$canary_res" == "FW=1|FW=0" ]]; then
	_pass "_execute_canary_probe sets OPENCODE_DISABLE_FILEWATCHER=1 on V2 and honors caller override"
else
	_fail "_execute_canary_probe mismatch: '$canary_res'"
fi

printf '\nHeadless V2 filewatcher tests: %d passed, %d failed\n' "$PASS" "$FAIL"
[[ "$FAIL" -eq 0 ]] || exit 1
exit 0
