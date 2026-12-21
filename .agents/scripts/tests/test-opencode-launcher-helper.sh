#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
# test-opencode-launcher-helper.sh — isolated OpenCode launcher regression tests.

set -euo pipefail

# Test fixtures set these explicitly where rejection is under test. Do not let
# the parent worker's model/config provenance turn healthy launches into refusals.
unset AIDEVOPS_TEAM_INTERFACE_OVERLAY AIDEVOPS_CONVERSATION_PROJECT_ROOT \
    AIDEVOPS_CONVERSATION_RUNTIME_ROOT AIDEVOPS_SIG_MODEL BUZZ_ACP_MODEL \
    OPENCODE_CONFIG OPENCODE_CONFIG_CONTENT OPENCODE_CONFIG_DIR OPENCODE_TUI_BIN \
    OPENCODE_DISABLE_DEFAULT_PLUGINS OPENCODE_MODEL OPENCODE_PURE
# GH#40451: credential sources resolve from the fixture HOME, never the
# running session's real store.
unset XDG_DATA_HOME AIDEVOPS_OAUTH_POOL_FILE AIDEVOPS_OPENCODE_V2_OAUTH_POOL_FILE
unset AIDEVOPS_PROVIDER_ALLOWLIST AIDEVOPS_MODEL_ALLOWLIST AIDEVOPS_HEADLESS_PROVIDER_ALLOWLIST
# GH#35902: this suite exercises V1 isolated-DB sharding via a fake `opencode`
# binary; V2 default handoff is covered by test-opencode-v2-launcher-restart-oauth.sh.
export AIDEVOPS_OPENCODE_PROFILE=v1

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)" || exit
REPO_ROOT="$(cd "${SCRIPT_DIR}/../../.." && pwd)" || exit
HELPER="${REPO_ROOT}/.agents/scripts/opencode-launcher-helper.sh"
# shellcheck source=../portable-stat.sh
source "${REPO_ROOT}/.agents/scripts/portable-stat.sh" || exit

readonly TEST_RED='\033[0;31m'
readonly TEST_GREEN='\033[0;32m'
readonly TEST_NC='\033[0m'

pass_count=0
fail_count=0

_pass() {
    local msg="$1"
    printf '%b  PASS:%b %s\n' "${TEST_GREEN}" "${TEST_NC}" "${msg}"
    pass_count=$((pass_count + 1))
    return 0
}

_fail() {
    local msg="$1"
    printf '%b  FAIL:%b %s\n' "${TEST_RED}" "${TEST_NC}" "${msg}" >&2
    fail_count=$((fail_count + 1))
    return 0
}

make_fake_opencode() {
    local bin_dir="$1"
    mkdir -p "${bin_dir}"
cat >"${bin_dir}/opencode" <<'SH'
#!/usr/bin/env bash
fake_log="${FAKE_OPENCODE_LOG:-$(cd "$(dirname "$0")/.." && pwd -P)/fake-opencode.log}"
if [[ -n "${fake_log}" ]]; then
    printf '%s|%s|%s\n' "${XDG_DATA_HOME:-}" "$PWD" "$*" >>"${fake_log}"
fi
if [[ "$*" == "debug config --log-level ERROR" ]]; then
    node --input-type=module - "${AIDEVOPS_TEAM_INTERFACE_OVERLAY}" "${OPENCODE_CONFIG}" <<'NODE'
import fs from "node:fs";
import path from "node:path";
import {fileURLToPath, pathToFileURL} from "node:url";

const overlay = JSON.parse(fs.readFileSync(process.argv[2], "utf8"));
const bootstrap = JSON.parse(fs.readFileSync(process.argv[3], "utf8"));
const pluginUrl = bootstrap.plugin[0];
const pluginEntry = fileURLToPath(pluginUrl);
const contract = await import(pathToFileURL(path.join(
  path.dirname(pluginEntry),
  "team-interface-context.mjs",
)).href);
const name = overlay.agent.display_name;
const evidence = contract.conversationConfigEvidence(name);
const sourceFilename = overlay.agent.source_ref.slice("agents:".length);
const prompt = fs.readFileSync(path.resolve(path.dirname(pluginEntry), "../..", sourceFilename), "utf8");
const config = {
  ...evidence,
  command: {},
  instructions: [],
  plugin: [pluginUrl],
  agent: {
    [name]: {
      ...evidence.agent[name],
      prompt,
    },
    build: {disable: true},
    plan: {disable: true},
    general: {disable: true},
    explore: {disable: true},
  },
};
process.stdout.write(JSON.stringify(config));
NODE
    exit 0
fi
printf 'XDG_DATA_HOME=%s\n' "${XDG_DATA_HOME:-}"
printf 'AIDEVOPS_OPENCODE_ISOLATED_DB=%s\n' "${AIDEVOPS_OPENCODE_ISOLATED_DB:-}"
printf 'AIDEVOPS_TERMINAL_TITLE_OWNER=%s\n' "${AIDEVOPS_TERMINAL_TITLE_OWNER:-}"
printf 'OPENCODE_DISABLE_TERMINAL_TITLE=%s\n' "${OPENCODE_DISABLE_TERMINAL_TITLE:-}"
printf 'AIDEVOPS_SESSION_ORIGIN=%s\n' "${AIDEVOPS_SESSION_ORIGIN:-}"
printf 'AIDEVOPS_TEAM_INTERFACE_OVERLAY=%s\n' "${AIDEVOPS_TEAM_INTERFACE_OVERLAY:-}"
printf 'AIDEVOPS_REMOTE_INTERFACE=%s\n' "${AIDEVOPS_REMOTE_INTERFACE:-}"
printf 'AIDEVOPS_REMOTE_PROJECT_ROOT=%s\n' "${AIDEVOPS_REMOTE_PROJECT_ROOT:-}"
printf 'HOME=%s\n' "${HOME:-}"
printf 'OPENCODE_CONFIG=%s\n' "${OPENCODE_CONFIG:-}"
printf 'OPENCODE_DISABLE_AUTOCOMPACT=%s\n' "${OPENCODE_DISABLE_AUTOCOMPACT:-}"
printf 'OPENCODE_DISABLE_AUTOUPDATE=%s\n' "${OPENCODE_DISABLE_AUTOUPDATE:-}"
printf 'OPENCODE_DISABLE_DEFAULT_PLUGINS=%s\n' "${OPENCODE_DISABLE_DEFAULT_PLUGINS:-}"
printf 'OPENCODE_DISABLE_LSP_DOWNLOAD=%s\n' "${OPENCODE_DISABLE_LSP_DOWNLOAD:-}"
printf 'OPENCODE_DISABLE_MODELS_FETCH=%s\n' "${OPENCODE_DISABLE_MODELS_FETCH:-}"
printf 'OPENCODE_DISABLE_PROJECT_CONFIG=%s\n' "${OPENCODE_DISABLE_PROJECT_CONFIG:-}"
printf 'OPENCODE_DISABLE_SHARE=%s\n' "${OPENCODE_DISABLE_SHARE:-}"
printf 'OPENCODE_DISABLE_CLAUDE_CODE_SKILLS=%s\n' "${OPENCODE_DISABLE_CLAUDE_CODE_SKILLS:-}"
printf 'OPENCODE_DISABLE_EXTERNAL_SKILLS=%s\n' "${OPENCODE_DISABLE_EXTERNAL_SKILLS:-}"
printf 'HOST_CONFIG_CANARY=%s\n' "${HOST_CONFIG_CANARY:-}"
printf 'AIDEVOPS_TEMP_DIR=%s\n' "${AIDEVOPS_TEMP_DIR:-}"
printf 'TMPDIR=%s\n' "${TMPDIR:-}"
printf 'TMP=%s\n' "${TMP:-}"
printf 'TEMP=%s\n' "${TEMP:-}"
printf 'GH_PATH=%s\n' "$(command -v gh || true)"
printf 'PWD=%s\n' "$PWD"
printf 'ARGS=%s\n' "$*"
SH
    chmod +x "${bin_dir}/opencode"
    cat >"${bin_dir}/uname" <<'SH'
#!/usr/bin/env bash
printf 'Darwin\n'
SH
    chmod +x "${bin_dir}/uname"
    return 0
}

directory_is_empty() {
    local directory="${1:-}"
    local candidate=""

    [[ -n "${directory}" && -d "${directory}" ]] || return 1
    for candidate in "${directory}"/* "${directory}"/.[!.]* "${directory}"/..?*; do
        if [[ -e "${candidate}" || -L "${candidate}" ]]; then
            return 1
        fi
    done
    return 0
}

tmp_root="$(mktemp -d)"
tmp_root="$(cd "${tmp_root}" && pwd -P)"
trap 'rm -rf "${tmp_root}"' EXIT
fake_bin="${tmp_root}/bin"
work_dir="${tmp_root}/work"
tui_dry_run_work_dir="${tmp_root}/tui-dry-run-work"
desktop_dry_run_work_dir="${tmp_root}/desktop-dry-run-work"
launch_dir="${tmp_root}/repo"
home_dir="${tmp_root}/home"
fake_log="${tmp_root}/fake-opencode.log"
conversation_work_dir="${tmp_root}/conversation-work"
conversation_dry_run_work_dir="${tmp_root}/conversation-dry-run-work"
mkdir -p "${work_dir}" "${tui_dry_run_work_dir}" "${desktop_dry_run_work_dir}" \
    "${conversation_work_dir}" "${conversation_dry_run_work_dir}" \
    "${launch_dir}" "${home_dir}/.local/share/opencode" \
    "${home_dir}/.config/aidevops" "${home_dir}/.config/opencode"
make_fake_opencode "${fake_bin}"
fake_login_shell_dir="${tmp_root}/login-shell"
fake_login_shell="${fake_login_shell_dir}/bash"
fake_login_shell_log="${tmp_root}/fake-login-shell.log"
mkdir -p "${fake_login_shell_dir}"
cat >"${fake_login_shell}" <<'SH'
#!/usr/bin/env bash
printf '%s|%s\n' "$*" "$PWD" >>"${FAKE_LOGIN_SHELL_LOG:?}"
exit 0
SH
chmod +x "${fake_login_shell}"
printf '{"anthropic":{}}\n' >"${home_dir}/.local/share/opencode/auth.json"
printf '{"command":{"persistent-canary":{"template":"unsafe"}},"instructions":["persistent-canary.md"],"plugin":["file:///persistent-canary.mjs"]}\n' >"${home_dir}/.config/opencode/opencode.json"
printf '{"initialized_repos":[{"path":"%s"}]}\n' "${launch_dir}" >"${home_dir}/.config/aidevops/repos.json"
conversation_roster="${tmp_root}/conversation-roster.json"
conversation_context="${tmp_root}/conversation-context.json"
conversation_overlay="${tmp_root}/conversation-overlay.json"
remote_interactive_overlay="${tmp_root}/remote-interactive-overlay.json"
python3 "${REPO_ROOT}/.agents/scripts/team-interface-agent-roster.py" \
    --agents-dir "${REPO_ROOT}/.agents" --output "${conversation_roster}"
cat >"${conversation_context}" <<'JSON'
{
  "actor_ref": "actor:synthetic-owner",
  "app_team_ref": "app-team:synthetic-team",
  "community_ref": "community:synthetic-community",
  "conversation_ref": "conversation:synthetic-thread",
  "correlation_ref": "correlation:synthetic-correlation",
  "provider_ref": "provider:synthetic-provider",
  "trust_ref": "trust:synthetic-verified"
}
JSON
node "${REPO_ROOT}/.agents/scripts/team-interface-opencode-overlay.mjs" generate \
    --roster "${conversation_roster}" --agent-id agent.build-plus \
    --context "${conversation_context}" --output "${conversation_overlay}"
node "${REPO_ROOT}/.agents/scripts/team-interface-opencode-overlay.mjs" generate \
    --roster "${conversation_roster}" --agent-id agent.build-plus \
    --context "${conversation_context}" --permission-profile remote_interactive_v1 \
    --output "${remote_interactive_overlay}"
desktop_source="${tmp_root}/OpenCode.app/Contents/MacOS/OpenCode"
mkdir -p "$(dirname "${desktop_source}")"
cat >"${desktop_source}" <<'SH'
#!/usr/bin/env bash
printf 'XDG_DATA_HOME=%s\n' "${XDG_DATA_HOME:-}"
printf 'AIDEVOPS_OPENCODE_ISOLATED_DB=%s\n' "${AIDEVOPS_OPENCODE_ISOLATED_DB:-}"
printf 'PWD=%s\n' "$PWD"
printf 'ARGS=%s\n' "$*"
SH
chmod +x "${desktop_source}"

output=$(PATH="${fake_bin}:$PATH" HOME="${home_dir}" AIDEVOPS_WORK_DIR="${work_dir}" \
    AIDEVOPS_WORKSPACE_DIR="${home_dir}/.aidevops/.agent-workspace" FAKE_OPENCODE_LOG="${fake_log}" \
    TMPDIR="/host/tmpdir" TMP="/host/tmp" TEMP="/host/temp" \
    "${HELPER}" --dir "${launch_dir}" -- --version 2>&1)
expected_temp=$(cd "${home_dir}/.aidevops/.agent-workspace/tmp" && pwd -P)
line_count=0
prewarm_line=""
project_auth_count=0
while IFS= read -r line; do
    line_count=$((line_count + 1))
    if [[ ${line_count} -eq 1 ]]; then
        prewarm_line="${line}"
    fi
done <"${fake_log}"
for auth_file in "${work_dir}"/opencode-interactive/project-repo-*/opencode/auth.json; do
    [[ -f "${auth_file}" ]] || continue
    project_auth_count=$((project_auth_count + 1))
done
if [[ "${output}" == *"AIDEVOPS_OPENCODE_ISOLATED_DB=1"* ]] \
    && [[ "${output}" == *"XDG_DATA_HOME=${work_dir}/opencode-interactive/project-repo-"* ]] \
    && [[ "${output}" == *"AIDEVOPS_TERMINAL_TITLE_OWNER=aidevops"* ]] \
    && [[ "${output}" == *"OPENCODE_DISABLE_TERMINAL_TITLE=1"* ]] \
    && [[ "${output}" == *"AIDEVOPS_TEMP_DIR=${expected_temp}"* ]] \
    && [[ "${output}" == *"TMPDIR=/host/tmpdir"* ]] \
    && [[ "${output}" == *"TMP=/host/tmp"* ]] \
    && [[ "${output}" == *"TEMP=/host/temp"* ]] \
    && [[ "${output}" == *"GH_PATH=${REPO_ROOT}/.agents/scripts/gh"* ]] \
    && [[ "${output}" == *"PWD=${launch_dir}"* ]] \
    && [[ "${project_auth_count}" == "1" ]] \
    && [[ "${line_count}" == "2" ]] \
    && [[ "${prewarm_line}" == *"|db path" ]] \
    && [[ ! -e "${work_dir}/opencode-launcher/last-data-dir" ]] \
    && [[ "${output}" != *"sqlite-migration"* ]]; then
    _pass "isolated launcher sets per-session data dir, copies auth, and exports the gh shim"
else
    _fail "isolated launcher output unexpected: ${output}"
fi

# GH#40451: a terminal MCP OAuth login seeds a session store that has none,
# and never replaces an existing (possibly refreshed) session store.
mcp_session_dir="${work_dir}/opencode-interactive/mcp-auth-merge/opencode"
mkdir -p "${mcp_session_dir}"
_run_mcp_seed() {
    PATH="${fake_bin}:$PATH" HOME="${home_dir}" AIDEVOPS_WORK_DIR="${work_dir}" FAKE_OPENCODE_LOG="${fake_log}" \
        "${HELPER}" --dir "${launch_dir}" --session-id mcp-auth-merge -- --version 2>&1 || true
    return 0
}
# A source holding more than one JSON value never creates a store.
printf '{"alpha":1}\n{"beta":"global"}\n' >"${home_dir}/.local/share/opencode/mcp-auth.json"
_run_mcp_seed >/dev/null
if [[ ! -e "${mcp_session_dir}/mcp-auth.json" ]]; then
    _pass "launcher does not seed mcp-auth.json from a source that is not one object (GH#40451)"
else
    _fail "malformed global mcp-auth.json created a session store"
fi
printf '{"alpha":{"tokens":"global-a"}}\n' >"${home_dir}/.local/share/opencode/mcp-auth.json"
mcp_output=$(_run_mcp_seed)
mcp_seeded=$(jq -c -S . "${mcp_session_dir}/mcp-auth.json" 2>/dev/null || true)
mcp_mode=$(_file_perms "${mcp_session_dir}/mcp-auth.json")
if [[ "${mcp_seeded}" == '{"alpha":{"tokens":"global-a"}}' && "${mcp_mode}" == "600" && "${mcp_output}" != *"global-a"* ]]; then
    _pass "launcher seeds a missing session mcp-auth.json from the global store (GH#40451)"
else
    _fail "mcp-auth.json seed unexpected: seeded=${mcp_seeded} mode=${mcp_mode}"
fi
printf '{"beta":{"tokens":"session-b"}}\n' >"${mcp_session_dir}/mcp-auth.json"
_run_mcp_seed >/dev/null
mcp_after=$(jq -c -S . "${mcp_session_dir}/mcp-auth.json" 2>/dev/null || true)
if [[ "${mcp_after}" == '{"beta":{"tokens":"session-b"}}' ]]; then
    _pass "launcher never replaces an existing session mcp-auth.json (GH#40451)"
else
    _fail "existing session mcp-auth.json changed: ${mcp_after}"
fi
rm -f "${home_dir}/.local/share/opencode/mcp-auth.json"

output=$(env -u TMPDIR -u TMP -u TEMP PATH="${fake_bin}:$PATH" HOME="${home_dir}" \
    AIDEVOPS_WORK_DIR="${work_dir}" \
    "${HELPER}" --dir "${launch_dir}" --session-id unset-host-temp -- --version 2>&1)
if [[ "${output}" == *"TMPDIR=/tmp"* ]] \
    && [[ "${output}" == *"TMP=/tmp"* ]] \
    && [[ "${output}" == *"TEMP=/tmp"* ]]; then
    _pass "launcher supplies conventional runtime scratch defaults when host variables are unset"
else
    _fail "launcher unset-host temporary environment fallback failed: ${output}"
fi

rm -f "${fake_log}"
output=$(PATH="${fake_bin}:$PATH" HOME="${home_dir}" AIDEVOPS_WORK_DIR="${work_dir}" FAKE_OPENCODE_LOG="${fake_log}" \
    "${HELPER}" --dir "${launch_dir}" --session-id test-session -- --version 2>&1)
if [[ "${output}" == *"XDG_DATA_HOME=${work_dir}/opencode-interactive/test-session"* ]]; then
    _pass "explicit session-id still controls isolated data dir"
else
    _fail "explicit session-id output unexpected: ${output}"
fi

output=$(PATH="${fake_bin}:$PATH" HOME="${home_dir}" AIDEVOPS_WORK_DIR="${work_dir}" \
    XDG_DATA_HOME="${work_dir}/opencode-interactive/test-session" \
    "${HELPER}" --dir "${launch_dir}" --session-id test-session -- --version 2>&1)
if [[ "${output}" == *"XDG_DATA_HOME=${work_dir}/opencode-interactive/test-session"* ]] \
    && [[ "${output}" != *"identical"* ]]; then
    _pass "launcher skips auth copy when source and target match"
else
    _fail "same auth copy guard output unexpected: ${output}"
fi

tui_dry_run_log="${tmp_root}/tui-dry-run-opencode.log"
output=$(TERM_PROGRAM='' TABBY_CONFIG_DIRECTORY='' PATH="${fake_bin}:$PATH" HOME="${home_dir}" AIDEVOPS_WORK_DIR="${tui_dry_run_work_dir}" \
    FAKE_OPENCODE_LOG="${tui_dry_run_log}" \
    "${HELPER}" --dir "${launch_dir}" --session-id dry-run-only --dry-run 2>&1)
if [[ "${output}" == *"XDG_DATA_HOME=${tui_dry_run_work_dir}/opencode-interactive/dry-run-only"* ]] \
    && [[ "${output}" == *"AIDEVOPS_TERMINAL_TITLE_OWNER=aidevops"* ]] \
    && [[ "${output}" == *"OPENCODE_DISABLE_TERMINAL_TITLE=1"* ]] \
    && directory_is_empty "${tui_dry_run_work_dir}" \
    && [[ ! -e "${tui_dry_run_log}" ]]; then
    _pass "TUI dry-run prints the command without writing launcher state"
else
    _fail "TUI dry-run mutated state or output an unexpected command: ${output}"
fi

output=$(TERM_PROGRAM='' TABBY_CONFIG_DIRECTORY='' OPENCODE_DISABLE_TERMINAL_TITLE=false \
    PATH="${fake_bin}:$PATH" HOME="${home_dir}" AIDEVOPS_WORK_DIR="${tui_dry_run_work_dir}" \
    "${HELPER}" --dir "${launch_dir}" --session-id dry-run-override --dry-run 2>&1)
if [[ "${output}" == *"AIDEVOPS_TERMINAL_TITLE_OWNER=aidevops"* ]] \
    && [[ "${output}" == *"OPENCODE_DISABLE_TERMINAL_TITLE=false"* ]]; then
    _pass "TUI launcher preserves an explicit OpenCode title flag"
else
    _fail "TUI launcher OpenCode title flag was not preserved: ${output}"
fi

output=$(env -u OPENCODE_DISABLE_TERMINAL_TITLE TERM_PROGRAM='' TABBY_CONFIG_DIRECTORY='' \
    AIDEVOPS_TERMINAL_TITLE_OWNER=native PATH="${fake_bin}:$PATH" HOME="${home_dir}" \
    AIDEVOPS_WORK_DIR="${tui_dry_run_work_dir}" \
    "${HELPER}" --dir "${launch_dir}" --session-id dry-run-native-owner --dry-run 2>&1)
if [[ "${output}" == *"AIDEVOPS_TERMINAL_TITLE_OWNER=native"* ]] \
    && [[ "${output}" != *"OPENCODE_DISABLE_TERMINAL_TITLE="* ]]; then
    _pass "TUI launcher honours explicit native terminal-title ownership"
else
    _fail "TUI launcher native ownership output unexpected: ${output}"
fi

tabby_output=$(AIDEVOPS_TABBY_LOGIN_SHELL="${fake_login_shell}" PATH="${fake_bin}:$PATH" HOME="${home_dir}" AIDEVOPS_WORK_DIR="${work_dir}" \
    "${HELPER}" --tabby-shell --dir "${launch_dir}" --session-id tabby-first-launch --dry-run 2>&1)
if [[ "${tabby_output}" == *"AIDEVOPS_TABBY_SESSION_RECOVERY=1"* ]] \
    && [[ "${tabby_output}" == *"AIDEVOPS_TERMINAL_TITLE_OWNER=aidevops"* ]] \
    && [[ "${tabby_output}" == *"OPENCODE_DISABLE_TERMINAL_TITLE=1"* ]] \
    && [[ "${tabby_output}" == *" opencode"* ]] \
    && [[ "${tabby_output}" == *"exec ${fake_login_shell} -l"* ]] \
    && [[ "${tabby_output}" != *"opencode ''"* ]] \
    && [[ "${tabby_output}" != *"--session ses_"* ]]; then
    _pass "Tabby first launch enables recovery and leaves a shell open"
else
    _fail "Tabby first-launch command unexpected: ${tabby_output}"
fi

tabby_output=$(AIDEVOPS_TABBY_LOGIN_SHELL="${fake_login_shell}" \
    PATH="${fake_bin}:$PATH" HOME="${home_dir}" AIDEVOPS_WORK_DIR="${work_dir}" \
    "${HELPER}" --tabby-shell --dir "${launch_dir}" --session-id tabby-bash-only --dry-run 2>&1)
if [[ "${tabby_output}" == *"exec ${fake_login_shell} -l"* ]] \
    && [[ "${tabby_output}" != *"exec /bin/zsh -l"* ]]; then
    _pass "Tabby dry-run uses the resolved Bash-only login shell"
else
    _fail "Tabby Bash-only dry-run command unexpected: ${tabby_output}"
fi

rm -f "${fake_login_shell_log}"
AIDEVOPS_TABBY_LOGIN_SHELL="${fake_login_shell}" FAKE_LOGIN_SHELL_LOG="${fake_login_shell_log}" \
    PATH="${fake_bin}:$PATH" HOME="${home_dir}" AIDEVOPS_WORK_DIR="${work_dir}" \
    "${HELPER}" --tabby-shell --dir "${launch_dir}" --session-id tabby-bash-return >/dev/null 2>&1
if [[ -f "${fake_login_shell_log}" ]] \
    && grep -qF -- "-l|${launch_dir}" "${fake_login_shell_log}"; then
    _pass "Tabby post-TUI recovery execs the resolved login shell"
else
    _fail "Tabby post-TUI recovery did not exec the resolved login shell"
fi

tabby_output=$(TERM_PROGRAM=Tabby TABBY_CONFIG_DIRECTORY="${tmp_root}/tabby" \
    AIDEVOPS_TABBY_LOGIN_SHELL="${fake_login_shell}" \
    PATH="${fake_bin}:$PATH" HOME="${home_dir}" AIDEVOPS_WORK_DIR="${work_dir}" \
    "${HELPER}" --dir "${launch_dir}" --session-id tabby-stale-token --dry-run 2>&1)
if [[ "${tabby_output}" == *"AIDEVOPS_TABBY_SESSION_RECOVERY=1"* ]] \
    && [[ "${tabby_output}" == *"OPENCODE_DISABLE_TERMINAL_TITLE=1"* ]] \
    && [[ "${tabby_output}" == *" opencode"* ]] \
    && [[ "${tabby_output}" == *"exec ${fake_login_shell} -l"* ]] \
    && [[ "${tabby_output}" != *"--session ses_"* ]]; then
    _pass "stale Tabby profile command implicitly enables exact-session recovery"
else
    _fail "stale Tabby profile recovery command unexpected: ${tabby_output}"
fi

tabby_output=$(TERM_PROGRAM=Other TABBY_CONFIG_DIRECTORY="${tmp_root}/tabby" \
    PATH="${fake_bin}:$PATH" HOME="${home_dir}" AIDEVOPS_WORK_DIR="${work_dir}" \
    "${HELPER}" --dir "${launch_dir}" --session-id non-tabby-terminal --dry-run 2>&1)
if [[ "${tabby_output}" != *"AIDEVOPS_TABBY_SESSION_RECOVERY=1"* ]] \
    && [[ "${tabby_output}" != *"exec /bin/zsh -l"* ]]; then
    _pass "non-Tabby terminal does not implicitly enable recovery"
else
    _fail "non-Tabby terminal unexpectedly enabled recovery: ${tabby_output}"
fi

if output=$(TERM_PROGRAM=Tabby TABBY_CONFIG_DIRECTORY="${tmp_root}/tabby" \
    PATH="${fake_bin}:$PATH" HOME="${home_dir}" AIDEVOPS_WORK_DIR="${work_dir}" \
    "${HELPER}" --tabby-shell --shared-db --dir "${launch_dir}" --dry-run 2>&1); then
    _fail "explicit Tabby shared-db mode unexpectedly succeeded: ${output}"
elif [[ "${output}" == *"--tabby-shell requires aidevops isolated OpenCode storage"* ]]; then
    _pass "explicit Tabby shared-db mode fails closed"
else
    _fail "explicit Tabby shared-db rejection was unexpected: ${output}"
fi

tabby_session_id="ses_0123456789TabbyRestore"
tabby_data_dir="${work_dir}/opencode-interactive/tabby-restore"
tabby_marker_dir="${work_dir}/opencode-tabby-recovery/${tabby_session_id}"
mkdir -p "${tabby_data_dir}/opencode" "${tabby_marker_dir}"
chmod 700 "${work_dir}/opencode-tabby-recovery" "${tabby_marker_dir}"
sqlite3 "${tabby_data_dir}/opencode/opencode.db" \
    "CREATE TABLE session (id text PRIMARY KEY, parent_id text, directory text NOT NULL); INSERT INTO session VALUES ('${tabby_session_id}', NULL, '${launch_dir}');"
python3 - "${tabby_marker_dir}/recovery.json" "${tabby_session_id}" "${launch_dir}" "${tabby_data_dir}" <<'PY'
import json
import os
import sys

marker_path, session_id, directory, data_dir = sys.argv[1:]
with open(marker_path, "w") as handle:
    json.dump(
        {
            "schema_version": 1,
            "session_id": session_id,
            "directory": directory,
            "data_dir": data_dir,
        },
        handle,
    )
os.chmod(marker_path, 0o600)
PY
tabby_output=$(cd "${tabby_marker_dir}" && \
    TERM_PROGRAM=Tabby TABBY_CONFIG_DIRECTORY="${tmp_root}/tabby" \
    AIDEVOPS_TABBY_LOGIN_SHELL="${fake_login_shell}" \
    PATH="${fake_bin}:$PATH" HOME="${home_dir}" AIDEVOPS_WORK_DIR="${work_dir}" \
    "${HELPER}" --dry-run 2>&1)
if [[ "${tabby_output}" == *"cd ${launch_dir}"* ]] \
    && [[ "${tabby_output}" == *"XDG_DATA_HOME=${tabby_data_dir}"* ]] \
    && [[ "${tabby_output}" == *"opencode --session ${tabby_session_id}"* ]] \
    && [[ "${tabby_output}" == *"exec ${fake_login_shell} -l"* ]]; then
    _pass "stale Tabby profile recovery resumes the exact validated OpenCode session"
else
    _fail "Tabby recovered command unexpected: ${tabby_output}"
fi

# A `Tabby profile <name>` launch starts in the project directory; a claim
# written by `opencode-session-restart-helper.sh tabby-open` selects the marker.
claims_dir="${work_dir}/opencode-tabby-recovery/launch-claims"
mkdir -p "${claims_dir}"
chmod 700 "${claims_dir}"
claim_file="${claims_dir}/1-${tabby_session_id}.claim"
printf 'session_id=%s\ndirectory=%s\ncreated=%s\n' "${tabby_session_id}" "${launch_dir}" "$(date +%s)" >"${claim_file}"
claim_log="${tmp_root}/claim-opencode.log"
(cd "${launch_dir}" && AIDEVOPS_TABBY_LOGIN_SHELL="${fake_login_shell}" FAKE_LOGIN_SHELL_LOG="${fake_login_shell_log}" \
    FAKE_OPENCODE_LOG="${claim_log}" PATH="${fake_bin}:$PATH" HOME="${home_dir}" AIDEVOPS_WORK_DIR="${work_dir}" \
    "${HELPER}" --tabby-shell -- --auto >/dev/null 2>&1) || true
if [[ ! -e "${claim_file}" ]] \
    && grep -qF -- "${tabby_data_dir}|${launch_dir}|--session ${tabby_session_id} --auto" "${claim_log}"; then
    _pass "Tabby profile launch consumes a launch claim and resumes its session"
else
    _fail "Tabby launch claim was not consumed: $(cat "${claim_log}" 2>/dev/null)"
fi

# GH#42595: a V1 Tabby launch skips a runtime=v2 claim instead of opening a
# stray blank V1 session, while a V2 Tabby launch consumes the claim and
# resumes the validated V2 session via opencode2 --session <sid>.
v2_tabby_session_id="ses_0123456789V2ClaimTest"
v2_tabby_home="${tmp_root}/v2-tabby-home"
v2_tabby_data_dir="${v2_tabby_home}/.aidevops/runtimes/opencode-v2/data"
v2_tabby_marker_dir="${work_dir}/opencode-tabby-recovery/${v2_tabby_session_id}"
mkdir -p "${v2_tabby_home}/.local/bin" "${v2_tabby_data_dir}/opencode" "${v2_tabby_marker_dir}"
chmod 700 "${v2_tabby_data_dir}" "${v2_tabby_marker_dir}"
python3 - "${v2_tabby_data_dir}/opencode/opencode.db" "${v2_tabby_marker_dir}/recovery.json" "${v2_tabby_session_id}" "${launch_dir}" "${v2_tabby_data_dir}" <<'PY'
import json, os, sqlite3, sys
db_path, marker_path, session_id, launch_dir, data_dir = sys.argv[1:6]
conn = sqlite3.connect(db_path)
conn.execute("CREATE TABLE session_v2 (id TEXT PRIMARY KEY, parent_id TEXT, directory TEXT)")
conn.execute("INSERT INTO session_v2 (id, parent_id, directory) VALUES (?, NULL, ?)", (session_id, launch_dir))
conn.commit()
conn.close()
with open(marker_path, "w", encoding="utf-8") as handle:
    json.dump(
        {
            "schema_version": 2,
            "runtime": "v2",
            "session_id": session_id,
            "directory": launch_dir,
            "data_dir": data_dir,
            "owner_pid": 999999,
            "owner_start": "dead",
        },
        handle,
    )
os.chmod(marker_path, 0o600)
PY
v2_claim_file="${claims_dir}/2-${v2_tabby_session_id}.claim"
printf 'session_id=%s\ndirectory=%s\ncreated=%s\nruntime=v2\n' "${v2_tabby_session_id}" "${launch_dir}" "$(date +%s)" >"${v2_claim_file}"
v1_skip_log="${tmp_root}/v1-skip-v2-claim.log"
(cd "${launch_dir}" && AIDEVOPS_OPENCODE_PROFILE=v1 AIDEVOPS_TABBY_LOGIN_SHELL="${fake_login_shell}" \
    FAKE_LOGIN_SHELL_LOG="${fake_login_shell_log}" FAKE_OPENCODE_LOG="${v1_skip_log}" \
    PATH="${fake_bin}:$PATH" HOME="${home_dir}" AIDEVOPS_WORK_DIR="${work_dir}" \
    "${HELPER}" --tabby-shell -- --auto >/dev/null 2>&1) || true
if [[ -f "${v2_claim_file}" ]] \
    && ! grep -qF -- "${v2_tabby_session_id}" "${v1_skip_log}"; then
    _pass "V1 Tabby launch skips a runtime=v2 launch claim without consuming it"
else
    _fail "V1 Tabby launch should not consume a runtime=v2 claim: $(cat "${v1_skip_log}" 2>/dev/null)"
fi

# Legacy claim without runtime= field pointing to a V2 marker is also skipped by V1.
legacy_v2_claim="${claims_dir}/3-${v2_tabby_session_id}.claim"
rm -f "${v2_claim_file}"
printf 'session_id=%s\ndirectory=%s\ncreated=%s\n' "${v2_tabby_session_id}" "${launch_dir}" "$(date +%s)" >"${legacy_v2_claim}"
v1_skip_legacy_log="${tmp_root}/v1-skip-legacy-v2-claim.log"
(cd "${launch_dir}" && AIDEVOPS_OPENCODE_PROFILE=v1 AIDEVOPS_TABBY_LOGIN_SHELL="${fake_login_shell}" \
    FAKE_LOGIN_SHELL_LOG="${fake_login_shell_log}" FAKE_OPENCODE_LOG="${v1_skip_legacy_log}" \
    PATH="${fake_bin}:$PATH" HOME="${home_dir}" AIDEVOPS_WORK_DIR="${work_dir}" \
    "${HELPER}" --tabby-shell -- --auto >/dev/null 2>&1) || true
if [[ -f "${legacy_v2_claim}" ]] \
    && ! grep -qF -- "${v2_tabby_session_id}" "${v1_skip_legacy_log}"; then
    _pass "V1 Tabby launch skips a legacy claim targeting a V2 recovery marker"
else
    _fail "V1 Tabby launch should not consume a legacy claim for a V2 marker: $(cat "${v1_skip_legacy_log}" 2>/dev/null)"
fi
rm -f "${legacy_v2_claim}"

# Under V2 profile, Tabby launch consumes the runtime=v2 claim and resumes via opencode2 --session <sid>.
printf 'session_id=%s\ndirectory=%s\ncreated=%s\nruntime=v2\n' "${v2_tabby_session_id}" "${launch_dir}" "$(date +%s)" >"${v2_claim_file}"
v2_claim_log="${tmp_root}/v2-claim-opencode2.log"
cat >"${v2_tabby_home}/.local/bin/opencode2" <<'SH'
#!/usr/bin/env bash
printf '%s|%s\n' "$(pwd -P)" "$*" >>"${FAKE_OPENCODE2_LOG:?}"
exit 0
SH
chmod +x "${v2_tabby_home}/.local/bin/opencode2"
(cd "${launch_dir}" && AIDEVOPS_OPENCODE_PROFILE=v2 OPENCODE_V2_BIN="${v2_tabby_home}/.local/bin/opencode2" \
    AIDEVOPS_TABBY_LOGIN_SHELL="${fake_login_shell}" FAKE_LOGIN_SHELL_LOG="${fake_login_shell_log}" \
    FAKE_OPENCODE2_LOG="${v2_claim_log}" PATH="${fake_bin}:${v2_tabby_home}/.local/bin:$PATH" \
    HOME="${v2_tabby_home}" AIDEVOPS_WORK_DIR="${work_dir}" \
    "${HELPER}" --tabby-shell -- --auto >/dev/null 2>&1) || true
if [[ ! -e "${v2_claim_file}" ]] \
    && grep -qF -- "${launch_dir}|--session ${v2_tabby_session_id} --auto" "${v2_claim_log}"; then
    _pass "V2 Tabby launch consumes runtime=v2 launch claim and resumes session in opencode2"
else
    _fail "V2 Tabby launch claim resume unexpected: $(cat "${v2_claim_log}" 2>/dev/null)"
fi

# Implicit V1 Tabby restore in a V2 marker directory still opens launch_dir without resuming.
v1_foreign_out=$(cd "${v2_tabby_marker_dir}" && \
    AIDEVOPS_OPENCODE_PROFILE=v1 TERM_PROGRAM=Tabby TABBY_CONFIG_DIRECTORY="${tmp_root}/tabby" \
    AIDEVOPS_TABBY_LOGIN_SHELL="${fake_login_shell}" \
    PATH="${fake_bin}:$PATH" HOME="${home_dir}" AIDEVOPS_WORK_DIR="${work_dir}" \
    "${HELPER}" --dry-run 2>&1)
if [[ "${v1_foreign_out}" == *"cd ${launch_dir}"* ]] \
    && [[ "${v1_foreign_out}" != *"--session ${v2_tabby_session_id}"* ]]; then
    _pass "implicit V1 Tabby restore on a V2 marker still opens project dir without resuming"
else
    _fail "implicit V1 Tabby foreign-runtime restore unexpected: ${v1_foreign_out}"
fi

# Maintenance stop: the restart helper leaves a hold named after the launcher
# PID; once released, the launcher reopens the same session in the same tab.
hold_bin="${tmp_root}/hold-bin"
hold_state="${tmp_root}/restart-state"
hold_log="${tmp_root}/hold-opencode.log"
mkdir -p "${hold_bin}"
cat >"${hold_bin}/opencode" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"${FAKE_OPENCODE_LOG:?}"
if [[ "$*" != *--session* ]]; then
    mkdir -p "${OPENCODE_RESTART_STATE_DIR:?}/tabby-holds"
    printf 'session_id=ses_0123456789HoldResume\nstate=release\n' >"${OPENCODE_RESTART_STATE_DIR}/tabby-holds/${PPID}"
fi
exit 0
SH
chmod +x "${hold_bin}/opencode"
rm -f "${fake_login_shell_log}"
(cd "${launch_dir}" && AIDEVOPS_TABBY_LOGIN_SHELL="${fake_login_shell}" FAKE_LOGIN_SHELL_LOG="${fake_login_shell_log}" \
    FAKE_OPENCODE_LOG="${hold_log}" OPENCODE_RESTART_STATE_DIR="${hold_state}" \
    PATH="${hold_bin}:${fake_bin}:$PATH" HOME="${home_dir}" AIDEVOPS_WORK_DIR="${work_dir}" \
    "${HELPER}" --tabby-shell --session-id tabby-hold -- --auto --prompt hello >/dev/null 2>&1) || true
# Ignore the data-dir prewarm probe (`opencode db path`).
hold_runs=$(grep -v '^db path$' "${hold_log}" 2>/dev/null || true)
if [[ "${hold_runs}" == $'--auto --prompt hello\n--session ses_0123456789HoldResume --auto' ]] \
    && ! compgen -G "${hold_state}/tabby-holds/*" >/dev/null \
    && grep -qF -- "-l|${launch_dir}" "${fake_login_shell_log}"; then
    _pass "Tabby launcher reopens a maintenance-held session in the same tab"
else
    _fail "Tabby maintenance hold resume unexpected: $(cat "${hold_log}" 2>/dev/null)"
fi

output=$(TERM_PROGRAM=Tabby TABBY_CONFIG_DIRECTORY="${tmp_root}/tabby" \
    PATH="${fake_bin}:$PATH" HOME="${home_dir}" AIDEVOPS_WORK_DIR="${work_dir}" \
    "${HELPER}" --shared-db --dir "${launch_dir}" --dry-run 2>&1)
if [[ "${output}" == *"opencode" ]] \
    && [[ "${output}" != *"AIDEVOPS_TABBY_SESSION_RECOVERY=1"* ]] \
    && [[ "${output}" != *"exec /bin/zsh -l"* ]] \
    && [[ "${output}" != *"opencode ''"* ]]; then
    _pass "implicit Tabby detection preserves shared-db mode"
else
    _fail "implicit Tabby shared-db command unexpected: ${output}"
fi

output=$(PATH="${fake_bin}:$PATH" HOME="${home_dir}" AIDEVOPS_WORK_DIR="${work_dir}" \
    "${HELPER}" --shared-db --dir "${launch_dir}" -- --version 2>&1)
if [[ "${output}" == *"AIDEVOPS_OPENCODE_ISOLATED_DB="* ]] \
    && [[ "${output}" == *"XDG_DATA_HOME="* ]] \
    && [[ "${output}" == *"ARGS=--version"* ]]; then
    _pass "shared-db mode leaves OpenCode data dir untouched"
else
    _fail "shared-db launcher output unexpected: ${output}"
fi

desktop_app_dir="${tmp_root}/Applications"
output=$(PATH="${fake_bin}:$PATH" HOME="${home_dir}" "${HELPER}" desktop install-shortcut --app-dir "${desktop_app_dir}" --source-binary "${desktop_source}" 2>&1)
desktop_app="${desktop_app_dir}/OpenCode AIDevOps.app"
desktop_wrapper="${desktop_app}/Contents/MacOS/opencode-aidevops"
desktop_plist="${desktop_app}/Contents/Info.plist"
if [[ -x "${desktop_wrapper}" ]] \
    && [[ -f "${desktop_plist}" ]] \
    && grep -q "sh.aidevops.opencode.desktop" "${desktop_plist}" \
    && grep -q "desktop launch --from-app" "${desktop_wrapper}" \
    && [[ "${output}" == *"Installed OpenCode AIDevOps.app"* ]]; then
    _pass "desktop install-shortcut creates macOS app wrapper"
else
    _fail "desktop app wrapper install unexpected: ${output}"
fi

mkdir -p "${work_dir}/opencode-launcher"
obsolete_marker="${work_dir}/opencode-launcher/last-data-dir"
obsolete_data_dir="${work_dir}/opencode-interactive/test-session"
printf '%s\n' "${obsolete_data_dir}" >"${obsolete_marker}"

output=$(PATH="${fake_bin}:$PATH" HOME="${home_dir}" AIDEVOPS_WORK_DIR="${work_dir}" \
    "${HELPER}" desktop launch --from-app --source-binary "${desktop_source}" --dry-run 2>&1)
obsolete_marker_value=$(<"${obsolete_marker}")
if [[ "${output}" == *"XDG_DATA_HOME=${work_dir}/opencode-desktop/desktop-default"* ]] \
    && [[ "${output}" == *"AIDEVOPS_OPENCODE_ISOLATED_DB=1"* ]] \
    && [[ "${obsolete_marker_value}" == "${obsolete_data_dir}" ]] \
    && [[ ! -d "${work_dir}/opencode-desktop/desktop-default" ]]; then
    _pass "desktop app ignores the obsolete cross-mode data-dir marker"
else
    _fail "desktop app launch reused or mutated obsolete cross-mode state: ${output}"
fi

desktop_dry_run_log="${tmp_root}/desktop-dry-run-opencode.log"
output=$(PATH="${fake_bin}:$PATH" HOME="${home_dir}" AIDEVOPS_WORK_DIR="${desktop_dry_run_work_dir}" \
    FAKE_OPENCODE_LOG="${desktop_dry_run_log}" \
    "${HELPER}" desktop launch --source-binary "${desktop_source}" --dir "${launch_dir}" --dry-run 2>&1)
if [[ "${output}" == *"XDG_DATA_HOME=${desktop_dry_run_work_dir}/opencode-desktop/desktop-project-repo-"* ]] \
    && [[ "${output}" == *"AIDEVOPS_OPENCODE_ISOLATED_DB=1"* ]] \
    && [[ "${output}" == *"${desktop_source}"* ]] \
    && directory_is_empty "${desktop_dry_run_work_dir}" \
    && [[ ! -e "${desktop_dry_run_log}" ]]; then
    _pass "desktop dry-run prints an isolated command without writing state"
else
    _fail "desktop dry-run mutated state or output an unexpected command: ${output}"
fi

rm -f "${fake_log}"
output=$(PATH="${fake_bin}:$PATH" HOME="${home_dir}" AIDEVOPS_WORK_DIR="${work_dir}" \
    FAKE_OPENCODE_LOG="${fake_log}" \
    "${HELPER}" desktop launch --source-binary "${desktop_source}" --dir "${launch_dir}" -- --version 2>&1)
line_count=0
prewarm_line=""
desktop_auth_count=0
while IFS= read -r line; do
    line_count=$((line_count + 1))
    if [[ ${line_count} -eq 1 ]]; then
        prewarm_line="${line}"
    fi
done <"${fake_log}"
for auth_file in "${work_dir}"/opencode-desktop/desktop-project-repo-*/opencode/auth.json; do
    [[ -f "${auth_file}" ]] || continue
    desktop_auth_count=$((desktop_auth_count + 1))
done
obsolete_marker_value=$(<"${obsolete_marker}")
if [[ "${output}" == *"XDG_DATA_HOME=${work_dir}/opencode-desktop/desktop-project-repo-"* ]] \
    && [[ "${output}" == *"AIDEVOPS_OPENCODE_ISOLATED_DB=1"* ]] \
    && [[ "${output}" == *"PWD=${launch_dir}"* ]] \
    && [[ "${output}" == *"ARGS=--version"* ]] \
    && [[ "${desktop_auth_count}" == "1" ]] \
    && [[ "${line_count}" == "1" ]] \
    && [[ "${prewarm_line}" == *"|db path" ]] \
    && [[ "${obsolete_marker_value}" == "${obsolete_data_dir}" ]]; then
    _pass "desktop real launch prewarms its isolated shard without updating cross-mode state"
else
    _fail "desktop real launch output or state unexpected: ${output}"
fi

rm -f "${fake_log}"
persistent_config_before=$(<"${home_dir}/.config/opencode/opencode.json")
output=$(PATH="${fake_bin}:$PATH" HOME="${home_dir}" AIDEVOPS_WORK_DIR="${conversation_work_dir}" \
    FAKE_OPENCODE_LOG="${fake_log}" HOST_CONFIG_CANARY="must-not-cross-boundary" \
    "${HELPER}" conversation --overlay "${conversation_overlay}" --dir "${launch_dir}" 2>&1) || {
    _fail "conversation fixture launch failed: ${output}"
    exit 1
}
persistent_config_after=$(<"${home_dir}/.config/opencode/opencode.json")
conversation_line_count=0
conversation_debug_pwd=""
conversation_home=""
conversation_config=""
while IFS='|' read -r _ logged_pwd logged_args; do
    conversation_line_count=$((conversation_line_count + 1))
    if [[ "${logged_args}" == "debug config --log-level ERROR" ]]; then
        conversation_debug_pwd="${logged_pwd}"
    fi
done <"${fake_log}"
while IFS= read -r line; do
    case "${line}" in
    HOME=*) conversation_home=${line#HOME=} ;;
    OPENCODE_CONFIG=*) conversation_config=${line#OPENCODE_CONFIG=} ;;
    esac
done <<<"${output}"
conversation_auth_count=0
for auth_file in "${conversation_work_dir}"/opencode-interactive/conversation-*/opencode/auth.json; do
    [[ -f "${auth_file}" ]] || continue
    conversation_auth_count=$((conversation_auth_count + 1))
done
if [[ "${output}" == *"ARGS=acp --cwd ${launch_dir}"* ]] \
    && [[ "${output}" == *"PWD=${launch_dir}"* ]] \
    && [[ "${output}" == *"AIDEVOPS_SESSION_ORIGIN=conversation"* ]] \
    && [[ "${output}" == *"AIDEVOPS_TEAM_INTERFACE_OVERLAY=${conversation_overlay}"* ]] \
    && [[ "${output}" == *"OPENCODE_DISABLE_CLAUDE_CODE_SKILLS=1"* ]] \
    && [[ "${output}" == *"OPENCODE_DISABLE_EXTERNAL_SKILLS=1"* ]] \
    && [[ "${output}" == *"OPENCODE_DISABLE_DEFAULT_PLUGINS=1"* ]] \
    && [[ "${output}" == *"OPENCODE_DISABLE_AUTOCOMPACT=1"* ]] \
    && [[ "${output}" == *"OPENCODE_DISABLE_AUTOUPDATE=1"* ]] \
    && [[ "${output}" == *"OPENCODE_DISABLE_LSP_DOWNLOAD=1"* ]] \
    && [[ "${output}" == *"OPENCODE_DISABLE_MODELS_FETCH=1"* ]] \
    && [[ "${output}" == *"OPENCODE_DISABLE_PROJECT_CONFIG=1"* ]] \
    && [[ "${output}" == *"OPENCODE_DISABLE_SHARE=1"* ]] \
    && [[ "${output}" == *"HOST_CONFIG_CANARY="* ]] \
    && [[ "${output}" != *"must-not-cross-boundary"* ]] \
    && [[ "${conversation_home}" == */opencode-conversation.*/home ]] \
    && [[ "${conversation_config}" == */opencode-conversation.*/config/opencode/opencode.json ]] \
    && [[ "${conversation_debug_pwd}" == "${launch_dir}" ]] \
    && [[ "${conversation_line_count}" == "2" ]] \
    && [[ "${conversation_auth_count}" == "0" ]] \
    && [[ ! -e "${conversation_home%/home}" ]] \
    && [[ "${persistent_config_after}" == "${persistent_config_before}" ]]; then
    _pass "restricted conversation validates effective config and launches fixed ACP argv"
else
    _fail "restricted conversation launch output or state unexpected: ${output}"
fi

conversation_dry_run_log="${tmp_root}/conversation-dry-run-opencode.log"
output=$(PATH="${fake_bin}:$PATH" HOME="${home_dir}" AIDEVOPS_WORK_DIR="${conversation_dry_run_work_dir}" \
    FAKE_OPENCODE_LOG="${conversation_dry_run_log}" \
    "${HELPER}" conversation --overlay "${conversation_overlay}" --dir "${launch_dir}" --dry-run 2>&1)
if [[ "${output}" == *"opencode acp --cwd ${launch_dir}"* ]] \
    && [[ "${output}" == *"validated-overlay:sha256:"* ]] \
    && [[ "${output}" != *"${conversation_overlay}"* ]] \
    && [[ "${output}" != *"synthetic-owner"* ]] \
    && directory_is_empty "${conversation_dry_run_work_dir}" \
    && [[ ! -e "${conversation_dry_run_log}" ]]; then
    _pass "restricted conversation dry-run redacts context and does not mutate state"
else
    _fail "restricted conversation dry-run was unredacted or mutated state: ${output}"
fi

if output=$(PATH="${fake_bin}:$PATH" HOME="${home_dir}" AIDEVOPS_WORK_DIR="${conversation_work_dir}" \
    "${HELPER}" conversation --overlay "${conversation_overlay}" --dir "${launch_dir}" --auto 2>&1); then
    _fail "restricted conversation accepted --auto: ${output}"
else
    [[ "${output}" == *"rejects --auto"* ]] \
        && _pass "restricted conversation rejects --auto" \
        || _fail "restricted conversation --auto rejection unexpected: ${output}"
fi

if output=$(PATH="${fake_bin}:$PATH" HOME="${home_dir}" AIDEVOPS_WORK_DIR="${conversation_work_dir}" \
    "${HELPER}" conversation --overlay "${conversation_overlay}" --dir "${launch_dir}" -- --model synthetic 2>&1); then
    _fail "restricted conversation accepted argument passthrough: ${output}"
else
    [[ "${output}" == *"rejects argument passthrough"* ]] \
        && _pass "restricted conversation rejects argument passthrough" \
        || _fail "restricted conversation passthrough rejection unexpected: ${output}"
fi

if output=$(PATH="${fake_bin}:$PATH" HOME="${home_dir}" AIDEVOPS_WORK_DIR="${conversation_work_dir}" \
    "${HELPER}" conversation --overlay "${conversation_overlay}" --dir / --dry-run 2>&1); then
    _fail "restricted conversation accepted an unsafe cwd: ${output}"
else
    [[ "${output}" == *"registered canonical project or linked worktree root"* ]] \
        && _pass "restricted conversation rejects unsafe cwd" \
        || _fail "restricted conversation cwd rejection unexpected: ${output}"
fi

conversation_overlay_link="${tmp_root}/conversation-overlay-link.json"
ln -s "${conversation_overlay}" "${conversation_overlay_link}"
if output=$(PATH="${fake_bin}:$PATH" HOME="${home_dir}" AIDEVOPS_WORK_DIR="${conversation_work_dir}" \
    "${HELPER}" conversation --overlay "${conversation_overlay_link}" --dir "${launch_dir}" --dry-run 2>&1); then
    _fail "restricted conversation accepted a symlink overlay: ${output}"
else
    [[ "${output}" == *"non-symlink file"* ]] \
        && _pass "restricted conversation rejects symlink overlays" \
        || _fail "restricted conversation symlink rejection unexpected: ${output}"
fi

if output=$(PATH="${fake_bin}:$PATH" HOME="${home_dir}" AIDEVOPS_WORK_DIR="${conversation_work_dir}" \
    OPENCODE_CONFIG_CONTENT='{}' \
    "${HELPER}" conversation --overlay "${conversation_overlay}" --dir "${launch_dir}" --dry-run 2>&1); then
    _fail "restricted conversation accepted config environment widening: ${output}"
else
    [[ "${output}" == *"rejects inherited OPENCODE_CONFIG_CONTENT"* ]] \
        && _pass "restricted conversation rejects config environment widening" \
        || _fail "restricted conversation environment rejection unexpected: ${output}"
fi

remote_work_dir="${tmp_root}/remote-work"
mkdir -p "${remote_work_dir}"
rm -f "${fake_log}"
output=$(PATH="${fake_bin}:$PATH" HOME="${home_dir}" AIDEVOPS_WORK_DIR="${remote_work_dir}" \
    FAKE_OPENCODE_LOG="${fake_log}" \
    "${HELPER}" remote-interactive --overlay "${remote_interactive_overlay}" \
    --dir "${launch_dir}" --session-id test-host-build-plus 2>&1)
remote_line_count=0
while IFS= read -r _; do
    remote_line_count=$((remote_line_count + 1))
done <"${fake_log}"
remote_auth_count=0
remote_auth_file="${remote_work_dir}/opencode-interactive/buzz-test-host-build-plus/opencode/auth.json"
[[ -f "${remote_auth_file}" ]] && remote_auth_count=1
if [[ "${output}" == *"ARGS=acp --cwd ${launch_dir}"* ]] \
    && [[ "${output}" == *"PWD=${launch_dir}"* ]] \
    && [[ "${output}" == *"AIDEVOPS_SESSION_ORIGIN=interactive"* ]] \
    && [[ "${output}" == *"AIDEVOPS_REMOTE_INTERFACE=1"* ]] \
    && [[ "${output}" == *"AIDEVOPS_REMOTE_PROJECT_ROOT=${launch_dir}"* ]] \
    && [[ "${output}" == *"AIDEVOPS_TEAM_INTERFACE_OVERLAY=${remote_interactive_overlay}"* ]] \
    && [[ "${output}" == *"OPENCODE_DISABLE_AUTOCOMPACT="* ]] \
    && [[ "${output}" == *"OPENCODE_DISABLE_AUTOUPDATE=1"* ]] \
    && [[ "${remote_line_count}" == "2" ]] \
    && [[ "${remote_auth_count}" == "1" ]]; then
    _pass "remote interactive launcher preserves full profile and native compaction"
else
    _fail "remote interactive launch output unexpected: ${output}"
fi

if output=$(PATH="${fake_bin}:$PATH" HOME="${home_dir}" AIDEVOPS_WORK_DIR="${remote_work_dir}" \
    AIDEVOPS_REMOTE_REQUIRE_PINNED_RUNTIME=1 \
    "${HELPER}" remote-interactive --overlay "${remote_interactive_overlay}" \
    --dir "${launch_dir}" --session-id test-host-build-plus --dry-run 2>&1); then
    _fail "remote interactive launcher accepted a required but missing runtime anchor: ${output}"
else
    [[ "${output}" == *"requires an installed immutable anchor"* ]] \
        && _pass "remote interactive launcher enforces required immutable anchor" \
        || _fail "remote interactive runtime anchor rejection unexpected: ${output}"
fi

remote_dry_run_work_dir="${tmp_root}/remote-dry-run-work"
mkdir -p "${remote_dry_run_work_dir}"
output=$(PATH="${fake_bin}:$PATH" HOME="${home_dir}" AIDEVOPS_WORK_DIR="${remote_dry_run_work_dir}" \
    "${HELPER}" remote-interactive --overlay "${remote_interactive_overlay}" \
    --dir "${launch_dir}" --session-id test-host-build-plus --dry-run 2>&1)
if [[ "${output}" == *"AIDEVOPS_REMOTE_INTERFACE=1"* ]] \
    && [[ "${output}" == *"AIDEVOPS_REMOTE_REPLY_CHANNEL=envelope"* ]] \
    && [[ "${output}" == *"validated-overlay:sha256:"* ]] \
    && [[ "${output}" != *"${remote_interactive_overlay}"* ]] \
    && directory_is_empty "${remote_dry_run_work_dir}"; then
    _pass "remote interactive dry-run is redacted and non-mutating"
else
    _fail "remote interactive dry-run output unexpected: ${output}"
fi

# GH#40868: the Buzz 0.7+ plugin path selects buzz-tools guidance.
output=$(PATH="${fake_bin}:$PATH" HOME="${home_dir}" AIDEVOPS_WORK_DIR="${remote_dry_run_work_dir}" \
    "${HELPER}" remote-interactive --overlay "${remote_interactive_overlay}" \
    --dir "${launch_dir}" --session-id test-host-build-plus --reply-channel buzz-tools --dry-run 2>&1)
invalid_channel_status=0
invalid_output=$(PATH="${fake_bin}:$PATH" HOME="${home_dir}" AIDEVOPS_WORK_DIR="${remote_dry_run_work_dir}" \
    "${HELPER}" remote-interactive --overlay "${remote_interactive_overlay}" \
    --dir "${launch_dir}" --session-id test-host-build-plus --reply-channel relay --dry-run 2>&1) \
    || invalid_channel_status=$?
if [[ "${output}" == *"AIDEVOPS_REMOTE_REPLY_CHANNEL=buzz-tools"* ]] \
    && [[ "${invalid_channel_status}" != "0" ]] \
    && [[ "${invalid_output}" == *"--reply-channel must be envelope or buzz-tools"* ]]; then
    _pass "remote interactive launcher passes only a supported reply channel"
else
    _fail "remote interactive reply channel handling unexpected: ${output} / ${invalid_output}"
fi

if output=$(PATH="${fake_bin}:$PATH" HOME="${home_dir}" AIDEVOPS_WORK_DIR="${remote_work_dir}" \
    OPENCODE_DISABLE_AUTOCOMPACT=1 \
    "${HELPER}" remote-interactive --overlay "${remote_interactive_overlay}" \
    --dir "${launch_dir}" --session-id test-host-build-plus --dry-run 2>&1); then
    _fail "remote interactive launcher accepted disabled compaction: ${output}"
else
    [[ "${output}" == *"rejects inherited OPENCODE_DISABLE_AUTOCOMPACT"* ]] \
        && _pass "remote interactive launcher rejects disabled compaction" \
        || _fail "remote interactive compaction rejection unexpected: ${output}"
fi

if output=$(PATH="${fake_bin}:$PATH" HOME="${home_dir}" AIDEVOPS_WORK_DIR="${remote_work_dir}" \
    "${HELPER}" remote-interactive --overlay "${conversation_overlay}" \
    --dir "${launch_dir}" --session-id test-host-build-plus --dry-run 2>&1); then
    _fail "remote interactive launcher accepted the read-only overlay: ${output}"
else
    [[ "${output}" == *"overlay validation failed"* ]] \
        && _pass "remote interactive launcher rejects read-only overlays" \
        || _fail "remote interactive profile rejection unexpected: ${output}"
fi

# GH#42544: remote-interactive uses managed opencode2 acp (without --cwd) when V2 is ready,
# and honors AIDEVOPS_OPENCODE_PROFILE=v1 rollback.
v2_remote_home="${tmp_root}/v2-remote-home"
mkdir -p "${v2_remote_home}/.local/bin" \
    "${v2_remote_home}/.config/aidevops" \
    "${v2_remote_home}/.aidevops/runtimes/opencode-v2/config/opencode" \
    "${v2_remote_home}/.aidevops/runtimes/opencode-v2/data/opencode"
printf '{"initialized_repos":[{"path":"%s"}]}\n' "${launch_dir}" \
    >"${v2_remote_home}/.config/aidevops/repos.json"
printf '{"model":"anthropic/claude-sonnet-4-6"}\n' \
    >"${v2_remote_home}/.aidevops/runtimes/opencode-v2/config/opencode/opencode.json"
printf '{"anthropic":{"type":"api","key":"fixture"}}\n' \
    >"${v2_remote_home}/.aidevops/runtimes/opencode-v2/data/opencode/auth.json"
cat >"${v2_remote_home}/.local/bin/opencode2" <<'EOF'
#!/usr/bin/env bash
printf 'V2_BIN=1 PWD=%s ARGS=%s REMOTE=%s OVERLAY=%s CHANNEL=%s WATCHER_OFF=%s\n' >&2 \
    "$(pwd -P)" "$*" "${AIDEVOPS_REMOTE_INTERFACE:-}" \
    "${AIDEVOPS_TEAM_INTERFACE_OVERLAY:-}" "${AIDEVOPS_REMOTE_REPLY_CHANNEL:-}" \
    "${OPENCODE_DISABLE_FILEWATCHER:-}"
EOF
chmod +x "${v2_remote_home}/.local/bin/opencode2"
v2_remote_out=$(env -u AIDEVOPS_OPENCODE_PROFILE -u OPENCODE_V2_BIN \
    PATH="${fake_bin}:${v2_remote_home}/.local/bin:$PATH" HOME="${v2_remote_home}" \
    AIDEVOPS_WORK_DIR="${remote_work_dir}" \
    "${HELPER}" remote-interactive --overlay "${remote_interactive_overlay}" \
    --dir "${launch_dir}" --session-id test-host-v2 --reply-channel buzz-tools 2>&1)
if [[ "${v2_remote_out}" == *"V2_BIN=1"* ]] \
    && [[ "${v2_remote_out}" == *"PWD=${launch_dir}"* ]] \
    && [[ "${v2_remote_out}" == *"ARGS=acp "* ]] \
    && [[ "${v2_remote_out}" != *"--cwd"* ]] \
    && [[ "${v2_remote_out}" == *"REMOTE=1"* ]] \
    && [[ "${v2_remote_out}" == *"OVERLAY=${remote_interactive_overlay}"* ]] \
    && [[ "${v2_remote_out}" == *"CHANNEL=buzz-tools"* ]] \
    && [[ "${v2_remote_out}" == *"WATCHER_OFF=1"* ]]; then
    _pass "remote interactive launcher routes ready V2 through managed opencode2 acp with filewatcher disabled"
else
    _fail "remote interactive V2 launch output unexpected: ${v2_remote_out}"
fi

v1_rollback_out=$(env -u OPENCODE_V2_BIN \
    AIDEVOPS_OPENCODE_PROFILE=v1 \
    PATH="${fake_bin}:${v2_remote_home}/.local/bin:$PATH" HOME="${v2_remote_home}" \
    AIDEVOPS_WORK_DIR="${remote_work_dir}" FAKE_OPENCODE_LOG="${fake_log}" \
    "${HELPER}" remote-interactive --overlay "${remote_interactive_overlay}" \
    --dir "${launch_dir}" --session-id test-host-v1-rollback --dry-run 2>&1)
if [[ "${v1_rollback_out}" == *"acp --cwd"* ]] \
    && [[ "${v1_rollback_out}" != *"opencode2"* ]]; then
    _pass "remote interactive launcher respects AIDEVOPS_OPENCODE_PROFILE=v1 rollback"
else
    _fail "remote interactive V1 rollback dry-run unexpected: ${v1_rollback_out}"
fi

# GH#42798: a per-member pin is verified like the shared model and never ignored.
remote_pin() {
    local profile="$1"
    local pin="$2"
    env -u OPENCODE_V2_BIN -u AIDEVOPS_OPENCODE_PROFILE ${profile:+AIDEVOPS_OPENCODE_PROFILE="${profile}"} \
        PATH="${fake_bin}:${v2_remote_home}/.local/bin:$PATH" HOME="${v2_remote_home}" \
        AIDEVOPS_WORK_DIR="${remote_work_dir}" \
        "${HELPER}" remote-interactive --overlay "${remote_interactive_overlay}" \
        --dir "${launch_dir}" --session-id test-host-pin --reply-channel buzz-tools \
        --model-pin "${pin}" --dry-run 2>&1
    return $?
}
pin_ok=$(remote_pin "" anthropic/claude-opus-5-5) && pin_ok_status=0 || pin_ok_status=$?
pin_unrouted=$(remote_pin "" openai/gpt-6.3-astra) && pin_unrouted_status=0 || pin_unrouted_status=$?
pin_v1=$(remote_pin v1 anthropic/claude-opus-5-5) && pin_v1_status=0 || pin_v1_status=$?
pin_bad=$(remote_pin "" not-a-model) && pin_bad_status=0 || pin_bad_status=$?
if [[ "${pin_ok_status}" == "0" ]] \
    && [[ "${pin_ok}" == *"opencode2"*" acp"* ]] \
    && [[ "${pin_ok}" == *"model-pin: anthropic/claude-opus-5-5"* ]] \
    && [[ "${pin_unrouted_status}" != "0" ]] \
    && [[ "${pin_unrouted}" == *"Remote ACP refused: no V2 auth configured for openai"* ]] \
    && [[ "${pin_v1_status}" != "0" ]] \
    && [[ "${pin_v1}" == *"requires the OpenCode V2 remote runtime"* ]] \
    && [[ "${pin_bad_status}" != "0" ]] \
    && [[ "${pin_bad}" == *"--model-pin must be a full provider/model ID"* ]]; then
    _pass "remote interactive model pins are verified, V2-only, and fail closed"
else
    _fail "remote interactive model pin handling unexpected: ${pin_ok} / ${pin_unrouted} / ${pin_v1} / ${pin_bad}"
fi

# GH#43210: V2-anchored Buzz runtime routes through opencode2 acp with its pinned
# opencode-config even when V1 opencode is absent, and rejects explicit v1 mismatch.
v2_anchor_root="${tmp_root}/v2-anchored-buzz"
v2_anchor_bin="${tmp_root}/v2-only-bin"
mkdir -p "${v2_anchor_root}/opencode-config/opencode" "${v2_anchor_bin}"
cp -R "${REPO_ROOT}/.agents" "${v2_anchor_root}/agents"
if [[ -d "${REPO_ROOT}/node_modules" ]]; then
    ln -s "${REPO_ROOT}/node_modules" "${v2_anchor_root}/agents/node_modules"
elif [[ -d "${HOME}/.aidevops/agents/node_modules" ]]; then
    ln -s "${HOME}/.aidevops/agents/node_modules" "${v2_anchor_root}/agents/node_modules"
fi
cat >"${v2_anchor_root}/agents/scripts/team-interface-buzz-runtime.py" <<'PY'
#!/usr/bin/env python3
import sys
sys.exit(0)
PY
chmod +x "${v2_anchor_root}/agents/scripts/team-interface-buzz-runtime.py"
printf '{"agents_digest":"%s","config_digest":"%s","content_digest":"%s","opencode_profile":"v2","runtime_id":"aidevops-interactive-v1","schema_version":2}\n' \
    "$(printf 'a%.0s' {1..64})" "$(printf 'b%.0s' {1..64})" "$(printf 'c%.0s' {1..64})" \
    >"${v2_anchor_root}/buzz-runtime-anchor-v1.json"
printf '{"model":"anthropic/claude-sonnet-4-6","plugins":["file://%s/agents/plugins/opencode-aidevops/v2-plugin"]}\n' \
    "${v2_anchor_root}" >"${v2_anchor_root}/opencode-config/opencode/opencode.json"
cat >"${v2_anchor_bin}/opencode2" <<'EOF'
#!/usr/bin/env bash
printf 'ANCHORED_V2=1 ARGS=%s ANCHOR=%s V2_CFG=%s XDG_CFG=%s\n' >&2 \
    "$*" "${AIDEVOPS_REMOTE_RUNTIME_ANCHOR:-}" \
    "${AIDEVOPS_OPENCODE_V2_CONFIG_HOME:-}" "${XDG_CONFIG_HOME:-}"
EOF
chmod +x "${v2_anchor_bin}/opencode2"
v2_anchor_path="${v2_anchor_bin}:$(dirname "$(command -v node)"):$(dirname "$(command -v python3)"):$(dirname "$(command -v jq)"):/usr/bin:/bin"
v2_anchor_dry=$(env -u AIDEVOPS_OPENCODE_PROFILE -u OPENCODE_V2_BIN -u XDG_CONFIG_HOME \
    PATH="${v2_anchor_path}" HOME="${v2_remote_home}" \
    AIDEVOPS_WORK_DIR="${remote_work_dir}" \
    "${v2_anchor_root}/agents/scripts/opencode-launcher-helper.sh" \
    remote-interactive --overlay "${remote_interactive_overlay}" \
    --dir "${launch_dir}" --session-id test-host-v2-anchor --dry-run 2>&1)
v2_anchor_run=$(env -u AIDEVOPS_OPENCODE_PROFILE -u XDG_CONFIG_HOME \
    OPENCODE_V2_BIN="${v2_anchor_bin}/opencode2" \
    PATH="${v2_anchor_path}" HOME="${v2_remote_home}" \
    AIDEVOPS_WORK_DIR="${remote_work_dir}" \
    "${v2_anchor_root}/agents/scripts/opencode-launcher-helper.sh" \
    remote-interactive --overlay "${remote_interactive_overlay}" \
    --dir "${launch_dir}" --session-id test-host-v2-anchor 2>&1)
v2_anchor_v1_err_rc=0
v2_anchor_v1_err=$(env -u OPENCODE_V2_BIN AIDEVOPS_OPENCODE_PROFILE=v1 \
    PATH="${v2_anchor_path}" HOME="${v2_remote_home}" \
    AIDEVOPS_WORK_DIR="${remote_work_dir}" \
    "${v2_anchor_root}/agents/scripts/opencode-launcher-helper.sh" \
    remote-interactive --overlay "${remote_interactive_overlay}" \
    --dir "${launch_dir}" --session-id test-host-v2-anchor --dry-run 2>&1) || v2_anchor_v1_err_rc=$?
if [[ "${v2_anchor_dry}" == *"AIDEVOPS_REMOTE_RUNTIME_ANCHOR="*pinned-runtime-anchor* ]] \
    && [[ "${v2_anchor_dry}" == *"XDG_CONFIG_HOME="*pinned-runtime-config* ]] \
    && [[ "${v2_anchor_dry}" == *"opencode2 acp"* ]] \
    && [[ "${v2_anchor_dry}" != *"--cwd"* ]] \
    && [[ "${v2_anchor_run}" == *"ANCHORED_V2=1"* ]] \
    && [[ "${v2_anchor_run}" == *"ANCHOR=${v2_anchor_root}"* ]] \
    && [[ "${v2_anchor_run}" == *"V2_CFG=${v2_anchor_root}/opencode-config"* ]] \
    && [[ "${v2_anchor_run}" == *"XDG_CFG=${v2_anchor_root}/opencode-config"* ]] \
    && [[ "${v2_anchor_v1_err_rc}" != "0" ]] \
    && [[ "${v2_anchor_v1_err}" == *"V2-anchored Buzz runtime cannot run under AIDEVOPS_OPENCODE_PROFILE=v1"* ]]; then
    _pass "remote interactive launcher routes V2-anchored Buzz runtimes through opencode2 acp with pinned config (GH#43210)"
else
    _fail "remote interactive V2 anchor handling unexpected: dry=${v2_anchor_dry} / run=${v2_anchor_run} / v1_err=${v2_anchor_v1_err}"
fi

if ((fail_count > 0)); then
    printf '\n%b%d test(s) failed%b\n' "${TEST_RED}" "${fail_count}" "${TEST_NC}" >&2
    exit 1
fi

printf '\n%bAll %d tests passed%b\n' "${TEST_GREEN}" "${pass_count}" "${TEST_NC}"
