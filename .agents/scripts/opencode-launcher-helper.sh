#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
#
# Launch OpenCode with aidevops-managed direct-client or server-owned data.
# Direct clients stay off the shared ~/.local/share/opencode/opencode.db hot spot;
# opt-in server clients share history through one loopback owner instead of SQLite.

set -Eeuo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)" || exit 1

# shellcheck disable=SC1091
if [[ -f "${SCRIPT_DIR}/shared-constants.sh" ]]; then
    source "${SCRIPT_DIR}/shared-constants.sh"
fi

[[ -z "${GREEN+x}" ]] && GREEN=$'\033[0;32m'
[[ -z "${YELLOW+x}" ]] && YELLOW=$'\033[1;33m'
[[ -z "${RED+x}" ]] && RED=$'\033[0;31m'
[[ -z "${NC+x}" ]] && NC=$'\033[0m'

print_info() { printf '%b[INFO]%b %s\n' "${YELLOW}" "${NC}" "$*"; return 0; }
print_success() { printf '%b[OK]%b %s\n' "${GREEN}" "${NC}" "$*"; return 0; }
print_error() { printf '%b[ERROR]%b %s\n' "${RED}" "${NC}" "$*" >&2; return 0; }

# GH#34125: AIDEVOPS_RUNTIME_POLICY binding vocabulary (vault_runtime_policy_bound).
# shellcheck source=vault-data-policy-helper.sh
source "${SCRIPT_DIR}/vault-data-policy-helper.sh"

# #aidevops:trust-boundary — stop host exporters before SDK initialization, not
# just plugin enrichment after startup. Disable telemetry conservatively while
# bound; shell hooks also stamp this protection into controlled subprocesses.
if vault_runtime_policy_bound; then
    export OTEL_SDK_DISABLED=true
    export OTEL_TRACES_EXPORTER=none OTEL_METRICS_EXPORTER=none OTEL_LOGS_EXPORTER=none
    unset OTEL_EXPORTER_OTLP_ENDPOINT OTEL_EXPORTER_OTLP_TRACES_ENDPOINT
    unset OTEL_EXPORTER_OTLP_METRICS_ENDPOINT OTEL_EXPORTER_OTLP_LOGS_ENDPOINT
    unset OTEL_EXPORTER_OTLP_HEADERS OTEL_EXPORTER_OTLP_TRACES_HEADERS
    unset OTEL_EXPORTER_OTLP_METRICS_HEADERS OTEL_EXPORTER_OTLP_LOGS_HEADERS
fi

OPT_DESKTOP_SOURCE_BINARY="--source-binary"
ERR_DIR_REQUIRES_PATH="--dir requires a path"
ERR_SESSION_ID_REQUIRES_VALUE="--session-id requires a value"
SERVER_CHILD_PID=""
SERVER_LOCK_DIR=""

usage() {
    cat <<'EOF'
Usage: aidevops opencode [options] [--] [opencode args...]
       aidevops opencode service install|status|start|stop|enable|disable [options]
       aidevops opencode managed --dir PATH [--session ses_...]
       aidevops opencode conversation --overlay FILE --dir PATH [--dry-run]
       aidevops opencode remote-interactive --overlay FILE --dir PATH --session-id ID [--reply-channel envelope|buzz-tools] [--model-pin PROVIDER/MODEL] [--dry-run]
       aidevops opencode server --dir PATH --port PORT [options]
       aidevops opencode attach URL --dir PATH [options]
       aidevops opencode-desktop [launch options]
       aidevops opencode-desktop install-shortcut [options]
       aidevops opencode-desktop status [options]
       aidevops opencode-rune [launch|status|install-shortcut] [options]

Launch OpenCode with an isolated per-project SQLite DB by default.

Options:
  --direct             Retain the original per-project history instead of managed routing
  --shared-db          Use OpenCode's normal shared data directory
  --dir PATH           Working directory for OpenCode (default: current dir)
  --session-id ID      Explicit isolated DB name (default: stable per-project shard)
  --tabby-shell        Restore Tabby's exact saved session, then leave the login shell open
  --dry-run            Print the environment/command without executing
  -h, --help           Show this help

Server options:
  --dir PATH           Project directory (default: current dir)
  --port PORT          Required loopback port (1-65535)
  --session-id ID      Explicit server shard name (default: stable per-project shard)
  --dry-run            Print without creating the shard or checking the listener
  Authentication environment variables are unsupported in this loopback prototype.

Attach options:
  --dir PATH           Project directory (default: current dir)
  --session ID         Resume a specific server-owned session
  --dry-run            Print without checking health or starting the TUI

Restricted conversation options:
  --overlay FILE       Canonical generated team-interface overlay
  --dir PATH           Verified OpenCode ACP working directory (required)
  --dry-run            Validate inputs and print a redacted fixed command
  Arbitrary passthrough, --auto, model overrides, and config/plugin bypasses are rejected.

Remote interactive options:
  --overlay FILE       Canonical generated remote-interactive team overlay
  --dir PATH           Registered linked worktree used for the full session
  --session-id ID      Stable per-agent isolated OpenCode data shard
  --reply-channel CH   envelope (default; Buzz 0.5 proxy publishes) or
                       buzz-tools (Buzz 0.7+ plugin; session has Buzz tools)
  --model-pin ID       OpenCode V2 only: this agent's exact provider/model for
                       turns and compaction, verified like the shared default;
                       an unroutable pin refuses to start (no fallback)
  --dry-run            Validate inputs and print a redacted fixed command
  Uses normal aidevops tools, MCPs, subagents, model routing, and compaction.

Examples:
  aidevops opencode
  aidevops opencode --dir ~/Git/aidevops
  aidevops opencode -- --version
  aidevops opencode conversation --overlay overlay.json --dir ~/Git/aidevops
  aidevops opencode server --dir ~/Git/aidevops --port 49036
  aidevops opencode attach http://127.0.0.1:49036 --dir ~/Git/aidevops
  aidevops opencode-desktop
  aidevops opencode-desktop install-shortcut
EOF
    return 0
}

desktop_usage() {
    cat <<EOF
Usage: aidevops opencode-desktop [launch options]
       aidevops opencode-desktop install-shortcut [options]
       aidevops opencode-desktop status [options]
       aidevops opencode-desktop native-enable | native-prefer-managed | native-disable
       aidevops opencode-desktop native-updates-on | native-updates-off
       aidevops opencode-desktop recovery --help
       aidevops opencode-desktop companion --help

For Desktop 2, run status to check the next launch. When compatible, open
/Applications/OpenCode.app from Finder or the Dock. OpenCode AIDevOps is
an optional fallback and can show a separate running Dock icon.
native-disable removes the zsh login probe and persists across updates.
native-prefer-managed explicitly prefers managed even with separate stock settings.
native-updates-on applies signed matching updates already staged by Desktop
while the app is closed, now and during future setup and runtime updates.
Use this launcher instead on other shells or when versions differ.
Quit an already running Desktop first. V1 and explicit data overrides keep
their separate stores. Set AIDEVOPS_OPENCODE_DESKTOP_AUTO_CONNECT=0 to opt out.

Launch options:
  --dir PATH             Working directory for Desktop (default: cwd; app bundle: HOME)
  --connect-managed      Request managed server/project selection (requires --dir and a capable Desktop)
  --session-id ID        Explicit isolated DB name (default: desktop-default or per-project)
  --data-dir PATH        Explicit XDG_DATA_HOME for Desktop
  ${OPT_DESKTOP_SOURCE_BINARY} PATH   OpenCode.app executable path
  --dry-run              Print the command without launching

Shortcut options:
  --name NAME            App display name (default: OpenCode AIDevOps)
  --app-dir PATH         Parent directory for the generated .app (default: ~/Applications)
  ${OPT_DESKTOP_SOURCE_BINARY} PATH   OpenCode.app executable path
  --dry-run              Print the target path without writing

Environment overrides:
  AIDEVOPS_OPENCODE_DESKTOP_APP_DIR       Parent directory for generated .app
  AIDEVOPS_OPENCODE_DESKTOP_BINARY        OpenCode Desktop executable path
  AIDEVOPS_OPENCODE_DESKTOP_DATA_DIR      Explicit Desktop XDG_DATA_HOME
EOF
    return 0
}

sql_escape_label() {
    local value="$1"
    value=${value//[^A-Za-z0-9._-]/-}
    value=${value#-}
    value=${value%-}
    printf '%s' "${value:-session}"
    return 0
}

copy_auth_json() {
    local target_data_dir="$1"
    local source_auth="${XDG_DATA_HOME:-${HOME}/.local/share}/opencode/auth.json"
    local target_auth="${target_data_dir}/opencode/auth.json"

    [[ -f "${source_auth}" ]] || return 0
    [[ "${source_auth}" == "${target_auth}" ]] && return 0
    mkdir -p "$(dirname "${target_auth}")" || return 1
    cp "${source_auth}" "${target_auth}" || return 1
    chmod 600 "${target_auth}" 2>/dev/null || true
    return 0
}

# seed_mcp_auth_json <target_data_dir>
# GH#40451: a terminal `opencode mcp auth NAME` writes the global
# mcp-auth.json, which a per-project XDG_DATA_HOME never reads. Seed a
# session store that has no mcp-auth.json yet with a copy of the global one.
# An existing session store is never replaced: OAuth refresh rotates tokens
# inside it, OpenCode takes no writer lock, and any read-then-replace could
# drop a rotated refresh token. Existing stores use the store-scoped login
# command that `aidevops_mcp connect` and mcp-diagnose.sh print. The copy is
# created with a no-clobber hard link, so a store created concurrently wins.
# Best-effort: the global file must hold exactly one JSON object. Only for
# stores owned by the user's interactive, desktop or server sessions, never
# conversation or worker stores. Contents are never printed.
seed_mcp_auth_json() {
    local target_data_dir="$1"
    local source_auth="${XDG_DATA_HOME:-${HOME}/.local/share}/opencode/mcp-auth.json"
    local target_auth="${target_data_dir}/opencode/mcp-auth.json"
    local temp_auth=""

    [[ -f "${source_auth}" ]] || return 0
    [[ "${source_auth}" == "${target_auth}" ]] && return 0
    [[ -e "${target_auth}" ]] && return 0
    command -v jq >/dev/null 2>&1 || return 0
    mkdir -p "$(dirname "${target_auth}")" || return 0
    temp_auth=$(umask 077 && mktemp "${target_auth}.XXXXXX") || return 0
    if jq -n --slurpfile global "${source_auth}" '
        if ($global | length) == 1 and ($global[0] | type) == "object"
        then $global[0] else error("expected one object") end' \
        >"${temp_auth}" 2>/dev/null && chmod 600 "${temp_auth}"; then
        ln "${temp_auth}" "${target_auth}" 2>/dev/null || true
    fi
    rm -f "${temp_auth}"
    return 0
}

prewarm_opencode_data_dir() {
    local target_data_dir="$1"

    # OpenCode writes a first-run database migration progress bar to stderr
    # before the TUI starts when opencode.db is absent. Run that migration with
    # stderr/stdout detached so the subsequent interactive TUI starts on a clean
    # terminal frame.
    [[ -f "${target_data_dir}/opencode/opencode.db" ]] && return 0
    XDG_DATA_HOME="${target_data_dir}" opencode db path >/dev/null 2>&1 || true
    return 0
}

build_session_data_dir() {
    local session_id="$1"
    local safe_id
    safe_id=$(sql_escape_label "${session_id}")
    printf '%s/opencode-interactive/%s' "${AIDEVOPS_WORK_DIR:-${HOME}/.aidevops/.agent-workspace/work}" "${safe_id}"
    return 0
}

build_server_data_dir() {
    local session_id="$1"
    local safe_id=""

    safe_id=$(sql_escape_label "${session_id}")
    printf '%s/opencode-server/%s' "${AIDEVOPS_WORK_DIR:-${HOME}/.aidevops/.agent-workspace/work}" "${safe_id}"
    return 0
}

build_project_session_id() {
    local launch_dir="$1"
    local resolved_dir=""
    local base_name=""
    local checksum=""

    resolved_dir=$(cd "${launch_dir}" && pwd -P) || resolved_dir="${launch_dir}"
    base_name=$(basename "${resolved_dir}")
    checksum=$(printf '%s' "${resolved_dir}" | cksum)
    checksum=${checksum%% *}
    printf 'project-%s-%s' "$(sql_escape_label "${base_name}")" "${checksum}"
    return 0
}

build_desktop_data_dir() {
    local session_id="$1"
    local launch_dir="${2:-}"
    local safe_id=""

    if [[ -z "${session_id}" ]]; then
        if [[ -n "${launch_dir}" ]]; then
            session_id="desktop-$(build_project_session_id "${launch_dir}")"
        else
            session_id="desktop-default"
        fi
    fi
    safe_id=$(sql_escape_label "${session_id}")
    printf '%s/opencode-desktop/%s' "${AIDEVOPS_WORK_DIR:-${HOME}/.aidevops/.agent-workspace/work}" "${safe_id}"
    return 0
}

validate_launch_directory() {
    local launch_dir="$1"

    if [[ ! -d "${launch_dir}" ]]; then
        print_error "Directory not found: ${launch_dir}"
        return 1
    fi
    return 0
}

resolve_tabby_recovery() {
    local recovered_cwd="$1"
    local work_dir="$2"
    local runtime="${3:-v1}"
    local expected_data_dir="${4:-}"
    local resolver="${SCRIPT_DIR}/../plugins/opencode-aidevops/session-recovery-marker.mjs"
    local -a resolver_args=(resolve --cwd "${recovered_cwd}" --work-dir "${work_dir}")
    local resolution=""
    local resolver_status=0
    local stderr_file=""

    if [[ "${runtime}" == "v2" ]]; then
        resolver_args+=(--runtime v2 --data-dir "${expected_data_dir}")
    fi

    require_node_cli || return 1
    TABBY_RECOVERY_ERROR=""
    stderr_file=$(mktemp) || stderr_file=""
    if [[ -n "${stderr_file}" ]]; then
        resolution=$(node "${resolver}" "${resolver_args[@]}" 2>"${stderr_file}") && resolver_status=0 || resolver_status=$?
        TABBY_RECOVERY_ERROR=$(head -c 400 "${stderr_file}" | tr '\r\n\t' '   ')
        rm -f "${stderr_file}"
    else
        resolution=$(node "${resolver}" "${resolver_args[@]}") && resolver_status=0 || resolver_status=$?
    fi
    if ((resolver_status == 0)); then
        IFS=$'\t' read -r TABBY_RECOVERY_LAUNCH_DIR TABBY_RECOVERY_DATA_DIR TABBY_RECOVERY_SESSION_ID <<<"${resolution}"
        if [[ -z "${TABBY_RECOVERY_LAUNCH_DIR}" || -z "${TABBY_RECOVERY_DATA_DIR}" || -z "${TABBY_RECOVERY_SESSION_ID}" ]]; then
            print_error "Tabby session recovery returned incomplete data"
            return 1
        fi
        return 0
    fi
    if ((resolver_status == 3)); then
        IFS=$'\t' read -r TABBY_RECOVERY_LAUNCH_DIR TABBY_RECOVERY_DATA_DIR TABBY_RECOVERY_SESSION_ID <<<"${resolution}"
        if [[ -z "${TABBY_RECOVERY_LAUNCH_DIR}" || -z "${TABBY_RECOVERY_DATA_DIR}" || -z "${TABBY_RECOVERY_SESSION_ID}" ]]; then
            print_error "Tabby session recovery returned incomplete data"
            return 1
        fi
        return 3
    fi
    if ((resolver_status == 4)); then
        # Foreign-runtime marker: open its project directory without resuming.
        TABBY_RECOVERY_LAUNCH_DIR="${resolution}"
        [[ -n "${TABBY_RECOVERY_LAUNCH_DIR}" ]] || return 1
        return 4
    fi
    ((resolver_status == 2)) && return 2
    print_error "Tabby session recovery marker validation failed"
    return 1
}

emit_tabby_current_directory() {
    local directory="$1"

    [[ "${directory}" != *$'\n'* && "${directory}" != *$'\r'* ]] || return 1
    printf '\033]1337;CurrentDir=%s\007' "${directory}" >/dev/tty || return 1
    return 0
}

opencode_args_contain_session() {
    local argument=""

    for argument in "$@"; do
        case "${argument}" in
        --session | --session=*) return 0 ;;
        esac
    done
    return 1
}

tabby_shell_mode() {
    local requested_mode="$1"
    local use_shared_db="$2"

    # Tabby recovery tokens contain a snapshot of the profile command. Tokens
    # saved before --tabby-shell was deployed keep launching plain
    # `aidevops opencode`; detect Tabby's environment so they self-heal.
    if ((requested_mode == 0 && use_shared_db == 0)) \
        && [[ "${TERM_PROGRAM:-}" == "Tabby" && -n "${TABBY_CONFIG_DIRECTORY:-}" ]]; then
        requested_mode=1
    fi
    printf '%s' "${requested_mode}"
    return 0
}

claim_terminal_title_ownership() {
    export AIDEVOPS_TERMINAL_TITLE_OWNER="${AIDEVOPS_TERMINAL_TITLE_OWNER:-aidevops}"
    if [[ "${AIDEVOPS_TERMINAL_TITLE_OWNER}" == "aidevops" ]]; then
        export OPENCODE_DISABLE_TERMINAL_TITLE="${OPENCODE_DISABLE_TERMINAL_TITLE:-1}"
    fi
    return 0
}

print_terminal_title_environment() {
    printf ' AIDEVOPS_TERMINAL_TITLE_OWNER=%q' "${AIDEVOPS_TERMINAL_TITLE_OWNER}"
    if [[ -n "${OPENCODE_DISABLE_TERMINAL_TITLE+x}" ]]; then
        printf ' OPENCODE_DISABLE_TERMINAL_TITLE=%q' "${OPENCODE_DISABLE_TERMINAL_TITLE}"
    fi
    return 0
}

resolve_tabby_login_shell() {
    local resolver="${SCRIPT_DIR}/tabby_shell_resolver.py"
    local shell_path=""

    if ! command -v python3 >/dev/null 2>&1; then
        print_error "python3 is required to resolve Tabby's login shell"
        return 1
    fi
    if ! shell_path=$(python3 "${resolver}" 2>/dev/null); then
        print_error "No safe executable login shell is available for Tabby recovery"
        return 1
    fi
    if [[ "${shell_path}" != /* || ! -f "${shell_path}" || ! -x "${shell_path}" ]]; then
        print_error "Resolved Tabby login shell is not an absolute executable: ${shell_path:-<empty>}"
        return 1
    fi
    printf '%s' "${shell_path}"
    return 0
}

# Maintenance restarts (opencode-session-restart-helper.sh) stop an idle TUI
# that runs under this launcher and leave a hold file named after the launcher
# PID. The launcher waits in the same Tabby tab until the helper releases the
# hold, then reopens the same session in place, so the tab keeps its profile
# name, colour and position. Shared with the restart helper; keep in sync.
tabby_maintenance_hold_file() {
    local state_dir="${OPENCODE_RESTART_STATE_DIR:-${HOME}/.aidevops/.agent-workspace/work/opencode-session-restart}"

    printf '%s/tabby-holds/%s' "${state_dir}" "$$"
    return 0
}

# read_tabby_hold_field <file> <key> — print one key=value field.
read_tabby_hold_field() {
    local hold_file="$1"
    local key="$2"
    local line=""

    [[ -f "${hold_file}" && ! -L "${hold_file}" && -O "${hold_file}" ]] || return 1
    while IFS= read -r line || [[ -n "${line}" ]]; do
        if [[ "${line}" == "${key}="* ]]; then
            printf '%s' "${line#"${key}="}"
            return 0
        fi
    done <"${hold_file}"
    return 1
}

# await_tabby_maintenance_release <hold-file> — print the session to reopen
# once the restart helper releases the hold. Returns 1 when there is no hold,
# the hold is invalid, the user interrupts, or the wait times out.
await_tabby_maintenance_release() {
    local hold_file="$1"
    local timeout="${AIDEVOPS_TABBY_MAINTENANCE_WAIT_SECONDS:-21600}"
    local waited=0
    local session=""
    local state=""
    local interrupted=0

    [[ "${timeout}" =~ ^[0-9]+$ ]] || timeout=21600
    session=$(read_tabby_hold_field "${hold_file}" session_id) || return 1
    if [[ ! "${session}" =~ ^ses_[A-Za-z0-9]{1,120}$ ]]; then
        rm -f "${hold_file}"
        return 1
    fi
    print_info "OpenCode maintenance paused session ${session}; it reopens in this tab when maintenance finishes (Ctrl-C for a shell)." >&2
    trap 'interrupted=1' INT
    while ((interrupted == 0 && waited < timeout)); do
        state=$(read_tabby_hold_field "${hold_file}" state) || break
        if [[ "${state}" == release ]]; then
            trap - INT
            rm -f "${hold_file}"
            printf '%s' "${session}"
            return 0
        fi
        sleep 2 || true
        waited=$((waited + 2))
    done
    trap - INT
    rm -f "${hold_file}"
    print_info "Not reopening automatically. Resume with: aidevops opencode --tabby-shell -- --session ${session}" >&2
    return 1
}

# Drop session-selection and prompt arguments before reopening a session.
tabby_resume_args() {
    local skip=0
    local argument=""

    TABBY_RESUME_ARGS=()
    for argument in "$@"; do
        if ((skip == 1)); then
            skip=0
            continue
        fi
        case "${argument}" in
        --session | -s | --prompt | -p) skip=1 ;;
        --session=* | --prompt=* | --continue | -c) ;;
        *) TABBY_RESUME_ARGS+=("${argument}") ;;
        esac
    done
    return 0
}

# GH#41081: a TUI killed by a signal (e.g. SIGBUS) cannot undo the xterm modes
# it enabled, so every mouse movement is typed into the shell as `35;126;60M`.
# save_terminal_settings prints `stty -g` for the terminal on stdin (empty when
# there is none); restore_terminal_after_tui_signal <status> <saved> turns off
# mouse tracking, bracketed paste and the alternate screen, shows the cursor
# and restores those settings when <status> is 128+signal.
save_terminal_settings() {
    [[ -t 0 ]] || return 0
    stty -g 2>/dev/null || true
    return 0
}

restore_terminal_after_tui_signal() {
    local status="$1"
    local saved_stty="$2"
    local signal_name=""

    ((status >= 128)) || return 0
    [[ -t 1 ]] || return 0
    printf '\033[?1000l\033[?1002l\033[?1003l\033[?1006l\033[?1015l\033[?2004l\033[?1049l\033[?25h'
    if [[ -n "${saved_stty}" && -t 0 ]]; then
        stty "${saved_stty}" 2>/dev/null || true
    fi
    signal_name=$(kill -l "$((status - 128))" 2>/dev/null) || signal_name="$((status - 128))"
    printf 'OpenCode exited on signal %s; terminal modes restored. Run reset if the terminal still misbehaves.\n' "${signal_name}" >&2
    return 0
}

# run_opencode_tui <opencode-args...> — never returns. Off a terminal, exec
# OpenCode as before. On a terminal, run it as a foreground child so the
# terminal can be restored after a signal death, then exit with its status.
run_opencode_tui() {
    local tui_bin="${OPENCODE_TUI_BIN:-opencode}"
    local saved_stty=""
    local status=0

    if [[ ! -t 0 || ! -t 1 ]]; then
        exec "${tui_bin}" "$@"
        return 1
    fi
    saved_stty=$(save_terminal_settings)
    # Survive an INT/TERM sent to the whole process group long enough to
    # restore the terminal. Handlers (unlike ignores) reset on exec, so
    # OpenCode itself keeps the default signal behaviour.
    trap ':' INT TERM
    "${tui_bin}" "$@" || status=$?
    trap - INT TERM
    restore_terminal_after_tui_signal "${status}" "${saved_stty}"
    exit "${status}"
}

run_tabby_tui_with_maintenance_resume() {
    local launch_dir="$1"
    shift
    local tui_bin="${OPENCODE_TUI_BIN:-opencode}"
    local -a tui_args=("$@")
    local hold_file=""
    local session=""
    local saved_stty=""
    local status=0

    hold_file=$(tabby_maintenance_hold_file)
    saved_stty=$(save_terminal_settings)
    while :; do
        # A TERM aimed at the TUI's process group must not end this launcher,
        # or Tabby closes the tab. A handler (unlike an ignore) resets on exec,
        # so OpenCode itself still receives the default TERM behaviour.
        trap ':' TERM
        status=0
        # Any TUI exit still leaves a shell open (existing profile behaviour).
        "${tui_bin}" ${tui_args[@]+"${tui_args[@]}"} || status=$?
        trap - TERM
        restore_terminal_after_tui_signal "${status}" "${saved_stty}"
        session=$(await_tabby_maintenance_release "${hold_file}") || break
        cd "${launch_dir}" || return 1
        tabby_resume_args ${tui_args[@]+"${tui_args[@]}"}
        tui_args=(--session "${session}" ${TABBY_RESUME_ARGS[@]+"${TABBY_RESUME_ARGS[@]}"})
    done
    return 0
}

resolve_opencode_tui_profile() {
    if [[ -n "${AIDEVOPS_OPENCODE_PROFILE:-}" ]]; then
        printf '%s' "${AIDEVOPS_OPENCODE_PROFILE}"
        return 0
    fi
    local profile_helper="${SCRIPT_DIR}/opencode-runtime-profile.py"
    if [[ -f "${profile_helper}" ]] && command -v python3 >/dev/null 2>&1; then
        local resolved=""
        resolved=$(python3 "${profile_helper}" selected 2>/dev/null || true)
        if [[ -n "${resolved}" ]]; then
            printf '%s' "${resolved}"
            return 0
        fi
    fi
    printf 'v1'
    return 0
}

resolve_opencode_v2_bin() {
    if [[ -n "${OPENCODE_V2_BIN:-}" && -x "${OPENCODE_V2_BIN}" ]]; then
        printf '%s' "${OPENCODE_V2_BIN}"
        return 0
    fi
    if [[ -x "${HOME}/.local/bin/opencode2" ]]; then
        printf '%s' "${HOME}/.local/bin/opencode2"
        return 0
    fi
    local from_path=""
    from_path=$(command -v opencode2 2>/dev/null || true)
    if [[ -n "${from_path}" && -x "${from_path}" ]]; then
        printf '%s' "${from_path}"
        return 0
    fi
    return 1
}

# GH#42406: before routing an implicit default launch to isolated opencode2,
# verify V2 has usable auth and a configured model so unconfigured installs
# fall back to V1 instead of silently starting a free default model. An
# explicit AIDEVOPS_OPENCODE_PROFILE=v2 opt-in bypasses this fallback.
V2_NOT_READY_REASON=""
v2_tui_runtime_ready() {
    V2_NOT_READY_REASON=""
    if [[ "${AIDEVOPS_OPENCODE_PROFILE:-}" == "v2" ]]; then
        return 0
    fi
    local profile_helper="${SCRIPT_DIR}/opencode-runtime-profile.py"
    if [[ ! -f "${profile_helper}" ]] || ! command -v python3 >/dev/null 2>&1; then
        return 0
    fi
    local readiness_out=""
    if readiness_out=$(python3 "${profile_helper}" v2-readiness 2>/dev/null); then
        return 0
    fi
    V2_NOT_READY_REASON="${readiness_out:-V2 runtime not configured}"
    return 1
}

resolve_opencode_v2_data_dir() {
    local v2_root="${AIDEVOPS_OPENCODE_V2_ROOT:-${HOME}/.aidevops/runtimes/opencode-v2}"
    printf '%s' "${AIDEVOPS_OPENCODE_V2_DATA_HOME:-${v2_root}/data}"
    return 0
}

# Returns "v2" when an isolated launch without a V1 data_dir/session_id will
# dispatch to opencode2, otherwise "v1".
effective_opencode_tui_runtime() {
    local session_id="${1:-}"
    if [[ -z "${session_id}" ]] && [[ "$(resolve_opencode_tui_profile)" == "v2" ]]; then
        if resolve_opencode_v2_bin >/dev/null 2>&1 && v2_tui_runtime_ready; then
            printf 'v2'
            return 0
        fi
    fi
    printf 'v1'
    return 0
}

# Strip OpenCode 1.x TUI flags that OpenCode 2.x top-level `opencode` rejects
# (e.g. --agent / --model are only accepted by `opencode run` / `opencode mini`).
V2_FILTERED_ARGS=()
strip_v2_unsupported_tui_args() {
    V2_FILTERED_ARGS=()
    local skip_next=0
    local arg=""
    for arg in "$@"; do
        if ((skip_next == 1)); then
            skip_next=0
            continue
        fi
        case "${arg}" in
        --agent | --model | -m)
            skip_next=1
            ;;
        --agent=* | --model=* | --pure | --fork)
            ;;
        *)
            V2_FILTERED_ARGS+=("${arg}")
            ;;
        esac
    done
    return 0
}

run_v2_tui() {
    local v2_bin="$1"
    local launch_dir="$2"
    local tabby_shell="$3"
    local dry_run="$4"
    shift 4
    strip_v2_unsupported_tui_args "$@"
    local -a opencode_args=(${V2_FILTERED_ARGS[@]+"${V2_FILTERED_ARGS[@]}"})
    local login_shell=""

    if ((tabby_shell == 1)); then
        login_shell=$(resolve_tabby_login_shell) || return 1
    fi

    if ((dry_run == 1)); then
        printf 'cd %q &&' "${launch_dir}"
        ((tabby_shell == 1)) && printf ' AIDEVOPS_TABBY_V2_RECOVERY=1'
        print_terminal_title_environment
        printf ' %q' "${v2_bin}"
        ((${#opencode_args[@]} == 0)) || printf ' %q' "${opencode_args[@]}"
        ((tabby_shell == 1)) && printf '; cd %q && exec %q -l' "${launch_dir}" "${login_shell}"
        printf '\n'
        return 0
    fi

    cd "${launch_dir}" || return 1
    if ((tabby_shell == 1)); then
        export AIDEVOPS_TABBY_V2_RECOVERY=1
        OPENCODE_TUI_BIN="${v2_bin}" run_tabby_tui_with_maintenance_resume "${launch_dir}" ${opencode_args[@]+"${opencode_args[@]}"}
        cd "${launch_dir}" || return 1
        if ! emit_tabby_current_directory "${launch_dir}"; then
            : # Shell startup will report the real project directory to Tabby.
        fi
        exec "${login_shell}" -l
        return 1
    fi
    OPENCODE_TUI_BIN="${v2_bin}" run_opencode_tui ${opencode_args[@]+"${opencode_args[@]}"}
    return 1
}

# GH#38587: keep uv tools/Python in the user's real locations, not the
# per-project data root that XDG_DATA_HOME is about to point at.
export_user_tool_dirs_before_isolation() {
    if command -v aidevops_export_user_tool_dirs >/dev/null 2>&1; then
        aidevops_export_user_tool_dirs
    fi
    return 0
}

run_isolated_tui() {
    local launch_dir="$1"
    local data_dir="$2"
    local tabby_shell="$3"
    local dry_run="$4"
    shift 4
    local -a opencode_args=("$@")
    local login_shell=""

    if ((tabby_shell == 1)); then
        login_shell=$(resolve_tabby_login_shell) || return 1
    fi

    if ((dry_run == 1)); then
        printf 'cd %q && TMPDIR=%q TMP=%q TEMP=%q XDG_DATA_HOME=%q AIDEVOPS_OPENCODE_ISOLATED_DB=1' "${launch_dir}" "${TMPDIR}" "${TMP}" "${TEMP}" "${data_dir}"
        ((tabby_shell == 1)) && printf ' AIDEVOPS_TABBY_SESSION_RECOVERY=1'
        print_terminal_title_environment
        printf ' opencode'
        ((${#opencode_args[@]} == 0)) || printf ' %q' "${opencode_args[@]}"
        ((tabby_shell == 1)) && printf '; cd %q && exec %q -l' "${launch_dir}" "${login_shell}"
        printf '\n'
        return 0
    fi

    mkdir -p "${data_dir}/opencode" || return 1
    # Keep stdout/stderr clean before exec: OpenCode's TUI is sensitive to any
    # pre-launch terminal output and can leave visible redraw artifacts.
    copy_auth_json "${data_dir}" || true
    seed_mcp_auth_json "${data_dir}"
    prewarm_opencode_data_dir "${data_dir}"

    cd "${launch_dir}" || return 1
    export_user_tool_dirs_before_isolation
    export XDG_DATA_HOME="${data_dir}"
    export AIDEVOPS_OPENCODE_ISOLATED_DB=1
    if ((tabby_shell == 1)); then
        export AIDEVOPS_TABBY_SESSION_RECOVERY=1
        run_tabby_tui_with_maintenance_resume "${launch_dir}" "${opencode_args[@]}"
        cd "${launch_dir}" || return 1
        if ! emit_tabby_current_directory "${launch_dir}"; then
            : # Shell startup will report the real project directory to Tabby.
        fi
        exec "${login_shell}" -l
        return 1
    fi
    run_opencode_tui ${opencode_args[@]+"${opencode_args[@]}"}
    return 1
}

require_opencode_cli() {
    if ! command -v opencode >/dev/null 2>&1; then
        print_error "opencode not found in PATH"
        return 1
    fi
    return 0
}

prepend_aidevops_gh_shim() {
    local shim_path="${SCRIPT_DIR}/gh"

    if [[ ! -x "${shim_path}" ]]; then
        print_error "aidevops gh shim is unavailable: ${shim_path}"
        return 1
    fi
    case ":${PATH}:" in
    *":${SCRIPT_DIR}:"*) ;;
    *) export PATH="${SCRIPT_DIR}:${PATH}" ;;
    esac
    return 0
}

require_node_cli() {
    if ! command -v node >/dev/null 2>&1; then
        print_error "node not found in PATH"
        return 1
    fi
    return 0
}

reject_server_auth_environment() {
    if [[ -n "${OPENCODE_SERVER_PASSWORD:-}" || -n "${OPENCODE_SERVER_USERNAME:-}" ]]; then
        print_error "Authenticated server mode is not supported by this loopback prototype. Unset OPENCODE_SERVER_PASSWORD and OPENCODE_SERVER_USERNAME."
        return 1
    fi
    return 0
}

reject_conversation_environment() {
    local variable=""
    local value=""

    for variable in \
        AIDEVOPS_TEAM_INTERFACE_OVERLAY \
        AIDEVOPS_CONVERSATION_PROJECT_ROOT \
        AIDEVOPS_CONVERSATION_RUNTIME_ROOT \
        AIDEVOPS_SIG_MODEL \
        BUZZ_ACP_MODEL \
        OPENCODE_CONFIG \
        OPENCODE_CONFIG_CONTENT \
        OPENCODE_CONFIG_DIR \
        OPENCODE_DISABLE_DEFAULT_PLUGINS \
        OPENCODE_MODEL \
        OPENCODE_PURE; do
        value="${!variable:-}"
        if [[ -n "${value}" ]]; then
            print_error "Restricted conversation mode rejects inherited ${variable}"
            return 1
        fi
    done
    reject_server_auth_environment || return 1
    return 0
}

canonical_conversation_directory() {
    local launch_dir="$1"
    local overlay_script="${SCRIPT_DIR}/team-interface-opencode-overlay.mjs"
    local repos_file="${HOME}/.config/aidevops/repos.json"
    local resolved_dir=""

    if [[ -z "${launch_dir}" || "${launch_dir}" == -* || "${launch_dir}" =~ [[:cntrl:]] ]]; then
        print_error "Restricted conversation cwd is invalid"
        return 1
    fi
    if [[ ! -f "${repos_file}" || -L "${repos_file}" ]]; then
        print_error "Registered repository metadata is unavailable"
        return 1
    fi
    if ! resolved_dir=$(node "${overlay_script}" validate-project-root \
        --dir "${launch_dir}" --repos "${repos_file}" 2>/dev/null); then
        print_error "Restricted conversation cwd must be a registered canonical project or linked worktree root"
        return 1
    fi
    printf '%s' "${resolved_dir}"
    return 0
}

canonical_conversation_overlay() {
    local overlay_path="$1"
    local overlay_dir=""
    local overlay_name=""
    local resolved_dir=""

    if [[ -z "${overlay_path}" || "${overlay_path}" != /* || "${overlay_path}" =~ [[:cntrl:]] ]]; then
        print_error "Restricted conversation overlay path must be absolute"
        return 1
    fi
    if [[ ! -f "${overlay_path}" || -L "${overlay_path}" ]]; then
        print_error "Restricted conversation overlay must be a regular non-symlink file"
        return 1
    fi
    overlay_dir=${overlay_path%/*}
    overlay_name=${overlay_path##*/}
    [[ -n "${overlay_dir}" ]] || overlay_dir="/"
    resolved_dir=$(cd "${overlay_dir}" && pwd -P) || return 1
    printf '%s/%s' "${resolved_dir%/}" "${overlay_name}"
    return 0
}

validate_conversation_overlay() {
    local overlay_path="$1"
    local permission_profile="${2:-conversation_read_only_v1}"
    local overlay_script="${SCRIPT_DIR}/team-interface-opencode-overlay.mjs"
    local overlay_digest=""

    if [[ ! -f "${overlay_script}" ]]; then
        print_error "Restricted conversation overlay validator is unavailable"
        return 1
    fi
    require_node_cli || return 1
    if ! overlay_digest=$(node "${overlay_script}" validate \
        --overlay "${overlay_path}" --agents-dir "${SCRIPT_DIR}/.." \
        --permission-profile "${permission_profile}" 2>/dev/null); then
        print_error "Restricted conversation overlay validation failed"
        return 1
    fi
    if [[ ! "${overlay_digest}" =~ ^sha256:[a-f0-9]{64}$ ]]; then
        print_error "Restricted conversation overlay validator returned an invalid digest"
        return 1
    fi
    printf '%s' "${overlay_digest}"
    return 0
}

reject_remote_interactive_environment() {
    local variable=""
    local value=""

	for variable in \
		AIDEVOPS_REMOTE_RUNTIME_ANCHOR \
		AIDEVOPS_REMOTE_PROJECT_ROOT \
		AIDEVOPS_REMOTE_REPLY_CHANNEL \
        AIDEVOPS_TEAM_INTERFACE_OVERLAY \
        OPENCODE_CONFIG \
        OPENCODE_CONFIG_CONTENT \
        OPENCODE_CONFIG_DIR \
        OPENCODE_DISABLE_AUTOCOMPACT \
        OPENCODE_DISABLE_DEFAULT_PLUGINS \
        OPENCODE_DISABLE_PROJECT_CONFIG \
        OPENCODE_MODEL \
        OPENCODE_PURE; do
        value="${!variable:-}"
        if [[ -n "${value}" ]]; then
            print_error "Remote interactive mode rejects inherited ${variable}"
            return 1
        fi
    done
	return 0
}

resolve_remote_runtime_anchor() {
	local runtime_root=""
	local marker=""
	local config_home=""
	local anchored_scripts=""
	runtime_root=$(cd "${SCRIPT_DIR}/../.." && pwd -P) || return 1
	marker="${runtime_root}/buzz-runtime-anchor-v1.json"
	config_home="${runtime_root}/opencode-config"
	if [[ ! -e "$marker" ]]; then
		return 2
	fi
	if [[ ! -f "$marker" || -L "$marker" || ! -f "${config_home}/opencode/opencode.json" || -L "${config_home}/opencode/opencode.json" ]]; then
		print_error "Remote interactive runtime anchor is incomplete or unsafe"
		return 1
	fi
	anchored_scripts=$(cd "${runtime_root}/agents/scripts" && pwd -P) || return 1
	if [[ "$anchored_scripts" != "$SCRIPT_DIR" ]]; then
		print_error "Remote interactive launcher is outside its runtime anchor"
		return 1
	fi
	if ! jq -e '
		def valid_digest: test("^[a-f0-9]{64}$");
		.schema_version == 2
		and .runtime_id == "aidevops-interactive-v1"
		and ((.opencode_profile // "v1") as $p | ($p == "v1" or $p == "v2"))
		and (.agents_digest | valid_digest)
		and (.config_digest | valid_digest)
		and (.content_digest | valid_digest)
	' "$marker" >/dev/null; then
		print_error "Remote interactive runtime anchor marker is invalid"
		return 1
	fi
	if ! python3 "${SCRIPT_DIR}/team-interface-buzz-runtime.py" verify-anchor \
		--root "$runtime_root" --runtime interactive >/dev/null; then
		print_error "Remote interactive runtime anchor content verification failed"
		return 1
	fi
	printf '%s' "$runtime_root"
	return 0
}

verify_conversation_effective_config() {
    local overlay_path="$1"
    local opencode_binary="$2"
    local canonical_dir="$3"
    shift 3
    local overlay_script="${SCRIPT_DIR}/team-interface-opencode-overlay.mjs"
    local -a runtime_environment=("$@")

    if ! (cd "${canonical_dir}" && env -i "${runtime_environment[@]}" \
        "${opencode_binary}" debug config --log-level ERROR 2>/dev/null) \
        | node "${overlay_script}" verify-effective --overlay "${overlay_path}" >/dev/null; then
        print_error "Effective OpenCode config did not preserve the restricted conversation boundary"
        return 1
    fi
    return 0
}

create_conversation_runtime() {
    local overlay_path="$1"
    local result_var="$2"
    local overlay_script="${SCRIPT_DIR}/team-interface-opencode-overlay.mjs"
    local created_runtime_root=""
    local unresolved_runtime_root=""
    local config_directory=""

    [[ "${result_var}" =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]] || return 1
    unresolved_runtime_root=$(mktemp -d "${AIDEVOPS_TEMP_DIR}/opencode-conversation.XXXXXX") || return 1
    if ! created_runtime_root=$(cd "${unresolved_runtime_root}" && pwd -P); then
        rm -rf "${unresolved_runtime_root}" 2>/dev/null || true
        return 1
    fi
    if ! chmod 700 "${created_runtime_root}" || ! mkdir -p \
        "${created_runtime_root}/cache" \
        "${created_runtime_root}/config/opencode" \
        "${created_runtime_root}/data/opencode" \
        "${created_runtime_root}/home" \
        "${created_runtime_root}/state" \
        "${created_runtime_root}/tmp" || ! chmod 700 \
        "${created_runtime_root}/cache" \
        "${created_runtime_root}/config" \
        "${created_runtime_root}/config/opencode" \
        "${created_runtime_root}/data" \
        "${created_runtime_root}/data/opencode" \
        "${created_runtime_root}/home" \
        "${created_runtime_root}/state" \
        "${created_runtime_root}/tmp"; then
        rm -rf "${created_runtime_root}" 2>/dev/null || true
        return 1
    fi
    config_directory="${created_runtime_root}/config/opencode"
    if ! node "${overlay_script}" prepare-config \
        --overlay "${overlay_path}" \
        --agents-dir "${SCRIPT_DIR}/.." \
        --output "${config_directory}/opencode.json" >/dev/null; then
        rm -rf "${created_runtime_root}" 2>/dev/null || true
        return 1
    fi
    printf -v "${result_var}" '%s' "${created_runtime_root}"
    return 0
}

cleanup_conversation_runtime() {
    local runtime_root="$1"
    [[ -n "${runtime_root}" && -d "${runtime_root}" ]] || return 0
    rm -rf "${runtime_root}" 2>/dev/null || return 1
    return 0
}

validate_server_port() {
    local port="$1"
    local port_pattern='^[1-9][0-9]{0,4}$'

    if [[ ! "${port}" =~ ${port_pattern} ]] || ((port > 65535)); then
        print_error "Port must be an integer from 1 to 65535: ${port:-<empty>}"
        return 1
    fi
    return 0
}

validate_loopback_url() {
    local server_url="$1"
    local url_pattern='^http://127[.]0[.]0[.]1:([1-9][0-9]{0,4})/?$'
    local port=""

    if [[ ! "${server_url}" =~ ${url_pattern} ]]; then
        print_error "Server URL must be an explicit loopback endpoint such as http://127.0.0.1:49036"
        return 1
    fi
    port="${BASH_REMATCH[1]}"
    validate_server_port "${port}" || return 1
    printf 'http://127.0.0.1:%s' "${port}"
    return 0
}

server_port_is_occupied() {
    local port="$1"
    local probe_available=0

    if command -v lsof >/dev/null 2>&1; then
        probe_available=1
        if lsof -iTCP:"${port}" -sTCP:LISTEN -P -n >/dev/null 2>&1; then
            return 0
        fi
    fi
    if command -v nc >/dev/null 2>&1; then
        probe_available=1
        if nc -z 127.0.0.1 "${port}" >/dev/null 2>&1; then
            return 0
        fi
    fi
    ((probe_available == 1)) && return 1
    print_error "Cannot verify port ${port}; install lsof or nc before starting server mode"
    return 2
}

server_shard_has_holders() {
    local data_dir="$1"
    local db_path="${data_dir}/opencode/opencode.db"
    local candidate=""
    local -a db_files=()

    for candidate in "${db_path}" "${db_path}-wal" "${db_path}-shm"; do
        [[ -e "${candidate}" ]] && db_files+=("${candidate}")
    done
    ((${#db_files[@]} > 0)) || return 1
    if ! command -v lsof >/dev/null 2>&1; then
        print_error "Cannot verify existing server shard holders because lsof is unavailable: ${data_dir}"
        return 2
    fi
    lsof "${db_files[@]}" >/dev/null 2>&1
    return $?
}

release_server_lock() {
    if [[ -n "${SERVER_LOCK_DIR}" ]]; then
        rm -f "${SERVER_LOCK_DIR}/pid" 2>/dev/null || true
        rmdir "${SERVER_LOCK_DIR}" 2>/dev/null || true
        SERVER_LOCK_DIR=""
    fi
    return 0
}

forward_server_signal() {
    local signal="$1"

    if [[ "${SERVER_CHILD_PID}" =~ ^[0-9]+$ ]] && kill -0 "${SERVER_CHILD_PID}" 2>/dev/null; then
        kill -s "${signal}" "${SERVER_CHILD_PID}" 2>/dev/null || true
    fi
    return 0
}

acquire_server_lock() {
    local data_dir="$1"
    local lock_dir="${data_dir}/.aidevops-server-owner"
    local owner_pid=""

    if ! mkdir "${lock_dir}" 2>/dev/null; then
        if [[ -r "${lock_dir}/pid" ]]; then
            read -r owner_pid <"${lock_dir}/pid" || owner_pid=""
        fi
        if [[ "${owner_pid}" =~ ^[0-9]+$ ]] && kill -0 "${owner_pid}" 2>/dev/null; then
            print_error "Server shard already has an owner (PID ${owner_pid}): ${data_dir}"
        else
            print_error "Server shard has a stale owner lock: ${lock_dir}. Verify no DB holders, then remove the lock."
        fi
        return 1
    fi
    if ! printf '%s\n' "$$" >"${lock_dir}/pid"; then
        rmdir "${lock_dir}" 2>/dev/null || true
        return 1
    fi
    SERVER_LOCK_DIR="${lock_dir}"
    return 0
}

validate_server_health() {
    local server_url="$1"
    local health_json=""
    local server_version=""
    local cli_version=""

    command -v curl >/dev/null 2>&1 || { print_error "curl is required to validate the OpenCode server"; return 1; }
    command -v jq >/dev/null 2>&1 || { print_error "jq is required to validate the OpenCode server"; return 1; }
    if ! health_json=$(curl --fail --silent --show-error --max-time 3 --noproxy '*' "${server_url}/global/health" 2>/dev/null); then
        print_error "OpenCode server health check failed: ${server_url}/global/health"
        return 1
    fi
    if ! server_version=$(printf '%s' "${health_json}" | jq -er 'select(.healthy == true) | .version | select(type == "string" and length > 0)' 2>/dev/null); then
        print_error "OpenCode server returned an invalid health response: ${server_url}/global/health"
        return 1
    fi
    if ! cli_version=$(opencode --version 2>/dev/null); then
        print_error "Could not determine the installed OpenCode CLI version"
        return 1
    fi
    cli_version=${cli_version#v}
    server_version=${server_version#v}
    if [[ "${server_version}" != "${cli_version}" ]]; then
        print_error "OpenCode server version ${server_version} does not match installed CLI version ${cli_version}"
        return 1
    fi
    return 0
}

xml_escape() {
    local value="$1"
    value=${value//&/\&amp;}
    value=${value//</\&lt;}
    value=${value//>/\&gt;}
    value=${value//\"/\&quot;}
    value=${value//\'/\&apos;}
    printf '%s' "${value}"
    return 0
}

write_file_if_changed() {
    local path="$1"
    local content="$2"
    local tmp_path="${path}.tmp.$$"

    if [[ -f "${path}" ]]; then
        printf '%s' "${content}" >"${tmp_path}" || return 1
        if cmp -s "${tmp_path}" "${path}"; then
            rm -f "${tmp_path}" || true
            return 0
        fi
        mv "${tmp_path}" "${path}" || return 1
        return 0
    fi
    printf '%s' "${content}" >"${path}" || return 1
    return 0
}

is_macos() {
    if [[ "$(uname -s)" == "Darwin" ]]; then
        return 0
    fi
    return 1
}

detect_desktop_binary() {
    local explicit_binary="${1:-}"

    if [[ -n "${explicit_binary}" ]]; then
        [[ -x "${explicit_binary}" ]] || return 1
        printf '%s' "${explicit_binary}"
        return 0
    fi
    if [[ -n "${AIDEVOPS_OPENCODE_DESKTOP_BINARY:-}" ]]; then
        [[ -x "${AIDEVOPS_OPENCODE_DESKTOP_BINARY}" ]] || return 1
        printf '%s' "${AIDEVOPS_OPENCODE_DESKTOP_BINARY}"
        return 0
    fi
    if [[ -x "/Applications/OpenCode.app/Contents/MacOS/OpenCode" ]]; then
        printf '%s' "/Applications/OpenCode.app/Contents/MacOS/OpenCode"
        return 0
    fi
    if [[ -x "${HOME}/Applications/OpenCode.app/Contents/MacOS/OpenCode" ]]; then
        printf '%s' "${HOME}/Applications/OpenCode.app/Contents/MacOS/OpenCode"
        return 0
    fi
    return 1
}

desktop_app_path() {
    local app_name="$1"
    local app_dir="$2"
    local safe_name=""

    safe_name=${app_name//\//-}
    safe_name=${safe_name:-OpenCode AIDevOps}
    printf '%s/%s.app' "${app_dir}" "${safe_name}"
    return 0
}

desktop_wrapper_content() {
    cat <<'EOF'
#!/usr/bin/env bash
set -Eeuo pipefail

helper="${AIDEVOPS_OPENCODE_LAUNCHER_HELPER:-${HOME}/.aidevops/agents/scripts/opencode-launcher-helper.sh}"
if [[ ! -x "${helper}" ]]; then
    osascript -e 'display alert "OpenCode AIDevOps launcher is not installed" message "Run aidevops update, then open this app again."' >/dev/null 2>&1 || true
    exit 1
fi

exec "${helper}" desktop launch --from-app "$@"
EOF
    return 0
}

desktop_plist_content() {
    local app_name="$1"
    local bundle_id="$2"
    local executable_name="$3"

    cat <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleName</key>
  <string>$(xml_escape "${app_name}")</string>
  <key>CFBundleDisplayName</key>
  <string>$(xml_escape "${app_name}")</string>
  <key>CFBundleIdentifier</key>
  <string>$(xml_escape "${bundle_id}")</string>
  <key>CFBundleVersion</key>
  <string>1</string>
  <key>CFBundlePackageType</key>
  <string>APPL</string>
  <key>CFBundleExecutable</key>
  <string>$(xml_escape "${executable_name}")</string>
  <key>LSMinimumSystemVersion</key>
  <string>10.13</string>
</dict>
</plist>
EOF
    return 0
}

cmd_desktop_install_shortcut() {
    local app_name="OpenCode AIDevOps"
    local app_dir="${AIDEVOPS_OPENCODE_DESKTOP_APP_DIR:-${HOME}/Applications}"
    local source_binary=""
    local dry_run=0

    while (($# > 0)); do
        case "$1" in
        --name)
            [[ $# -ge 2 ]] || { print_error "--name requires a value"; return 1; }
            app_name="$2"
            shift 2
            ;;
        --app-dir)
            [[ $# -ge 2 ]] || { print_error "--app-dir requires a path"; return 1; }
            app_dir="$2"
            shift 2
            ;;
        "${OPT_DESKTOP_SOURCE_BINARY}")
            [[ $# -ge 2 ]] || { print_error "${OPT_DESKTOP_SOURCE_BINARY} requires a path"; return 1; }
            source_binary="$2"
            shift 2
            ;;
        --dry-run)
            dry_run=1
            shift
            ;;
        --help | -h)
            desktop_usage
            return 0
            ;;
        *)
            print_error "Unknown install-shortcut option: $1"
            return 1
            ;;
        esac
    done

    if ! is_macos; then
        print_info "OpenCode Desktop app shortcut install is currently macOS-only"
        return 0
    fi
    if ! detect_desktop_binary "${source_binary}" >/dev/null 2>&1; then
        print_info "OpenCode Desktop app not found; skipping shortcut install"
        return 3
    fi

    local app_path=""
    local contents_dir=""
    local macos_dir=""
    local plist_path=""
    local executable_name="opencode-aidevops"
    local executable_path=""
    local bundle_id="sh.aidevops.opencode.desktop"

    app_path=$(desktop_app_path "${app_name}" "${app_dir}")
    contents_dir="${app_path}/Contents"
    macos_dir="${contents_dir}/MacOS"
    plist_path="${contents_dir}/Info.plist"
    executable_path="${macos_dir}/${executable_name}"

    if ((dry_run == 1)); then
        printf '%s\n' "${app_path}"
        return 0
    fi

    mkdir -p "${macos_dir}" || return 1
    write_file_if_changed "${plist_path}" "$(desktop_plist_content "${app_name}" "${bundle_id}" "${executable_name}")" || return 1
    write_file_if_changed "${executable_path}" "$(desktop_wrapper_content)" || return 1
    chmod 755 "${executable_path}" || return 1
    print_success "Installed ${app_name}.app at ${app_path}"
    return 0
}

desktop_launch_guidance() {
    local binary="$1"
    if [[ -n "${AIDEVOPS_OPENCODE_DESKTOP_DATA_DIR:-}" ]] || ! desktop_uses_v2_service "$binary"; then
        print_info "Managed Desktop 2 auto-connect is not selected or unavailable. Check your profile before opening a managed layout."
    elif [[ "$binary" != /Applications/OpenCode.app/Contents/MacOS/OpenCode ]]; then
        print_info "Custom app: use the managed fallback with aidevops opencode-desktop --source-binary PATH"
    else
        python3 -B "${SCRIPT_DIR}/opencode_desktop_native.py" status ||
            print_info "For managed V2, use the fallback: aidevops opencode-desktop"
    fi
    return 0
}

cmd_desktop_status() {
    local app_name="OpenCode AIDevOps"
    local app_dir="${AIDEVOPS_OPENCODE_DESKTOP_APP_DIR:-${HOME}/Applications}"
    local source_binary=""
    local app_path=""

    while (($# > 0)); do
        case "$1" in
        --name)
            [[ $# -ge 2 ]] || { print_error "--name requires a value"; return 1; }
            app_name="$2"
            shift 2
            ;;
        --app-dir)
            [[ $# -ge 2 ]] || { print_error "--app-dir requires a path"; return 1; }
            app_dir="$2"
            shift 2
            ;;
        "${OPT_DESKTOP_SOURCE_BINARY}")
            [[ $# -ge 2 ]] || { print_error "${OPT_DESKTOP_SOURCE_BINARY} requires a path"; return 1; }
            source_binary="$2"
            shift 2
            ;;
        --help | -h)
            desktop_usage
            return 0
            ;;
        *)
            print_error "Unknown status option: $1"
            return 1
            ;;
        esac
    done

    local desktop_binary=""
    if desktop_binary=$(detect_desktop_binary "${source_binary}"); then
        desktop_launch_guidance "$desktop_binary"
    else
        print_info "OpenCode Desktop source app not found"
    fi
    app_path=$(desktop_app_path "${app_name}" "${app_dir}")
    if [[ -d "${app_path}" ]]; then
        print_info "Optional shortcut installed: ${app_path}"
    else
        print_info "Optional shortcut not installed: ${app_path}"
    fi
    return 0
}

desktop_uses_v2_service() {
    local binary="$1"
    local plist="${binary%/MacOS/*}/Info.plist"
    local root="${AIDEVOPS_OPENCODE_V2_ROOT:-$HOME/.aidevops/runtimes/opencode-v2}"
    [[ "${AIDEVOPS_OPENCODE_DESKTOP_AUTO_CONNECT:-1}" == 1 && -x "$binary" && -f "$plist" ]] || return 1
    [[ -x "$root/runtime/node_modules/.bin/opencode2" && "$(resolve_opencode_tui_profile)" == v2 ]] || return 1
    [[ "$(plutil -extract CFBundleIdentifier raw -o - "$plist" 2>/dev/null)" == ai.opencode.desktop ]] || return 1
    [[ "$(plutil -extract CFBundleShortVersionString raw -o - "$plist" 2>/dev/null)" == 2.* ]] || return 1
    return 0
}

managed_desktop_ready() {
    # Avoid caching the wrong API protocol after an offline first probe.
    # Desktop's private preferences and its separate local history stay untouched.
    if [[ -f "${HOME}/.config/aidevops/opencode-service.json" ]]; then
        python3 "${SCRIPT_DIR}/opencode-service-helper.py" desktop-ready || return 1
    fi
    return 0
}

execute_desktop_launch() {
    local dry_run="$1"
    local launch_dir="$2"
    local data_dir="$3"
    local desktop_binary="$4"
    shift 4

    if ((dry_run == 1)); then
        printf 'cd %q && TMPDIR=%q TMP=%q TEMP=%q XDG_DATA_HOME=%q AIDEVOPS_OPENCODE_ISOLATED_DB=1 %q' "${launch_dir}" "${TMPDIR}" "${TMP}" "${TEMP}" "${data_dir}" "${desktop_binary}"
        printf ' %q' "$@"
        printf '\n'
        return 0
    fi

    managed_desktop_ready || return 1
    mkdir -p "${data_dir}/opencode" || return 1
    copy_auth_json "${data_dir}" || true
    seed_mcp_auth_json "${data_dir}"
    prewarm_opencode_data_dir "${data_dir}"

    cd "${launch_dir}" || return 1
    export_user_tool_dirs_before_isolation
    export XDG_DATA_HOME="${data_dir}"
    export AIDEVOPS_OPENCODE_ISOLATED_DB=1
    exec "${desktop_binary}" "$@"
    return 1
}

launch_desktop_client() {
    local desktop_binary="$1" launch_dir="$2" launch_dir_set="$3" dry_run="$4"
    local connect_managed="$5" session_id="$6" data_dir="$7"
    shift 7
    # Official Desktop 2 uses the Rune client. Explicit storage/connection
    # choices retain the original V1 path. Reject endpoint overrides in Rune.
    if ((connect_managed == 0)) && [[ -z "$session_id$data_dir" ]] && desktop_uses_v2_service "$desktop_binary"; then
        local -a native_args=(launch --native-service-file --source-binary "$desktop_binary" --dir "$launch_dir")
        if ((dry_run == 1)); then native_args+=(--dry-run); fi
        exec "${SCRIPT_DIR}/opencode-rune-launcher.sh" "${native_args[@]}" -- "$@"
        return 1
    fi
    if ((connect_managed == 1)); then
        ((launch_dir_set == 1)) || { print_error "--connect-managed requires an explicit --dir"; return 1; }
        local connection_link=""
        local -a connection_args=(desktop-link --desktop-binary "${desktop_binary}" --dir "${launch_dir}")
        if ((dry_run == 1)); then connection_args+=(--dry-run); fi
        connection_link=$(python3 "${SCRIPT_DIR}/opencode-service-helper.py" "${connection_args[@]}") || return 1
        set -- "$@" "$connection_link"
    fi
    if [[ -z "${data_dir}" ]]; then
        local project=""
        if ((launch_dir_set == 1)); then project="$launch_dir"; fi
        data_dir=$(build_desktop_data_dir "$session_id" "$project") || return 1
    fi
    execute_desktop_launch "$dry_run" "$launch_dir" "$data_dir" "$desktop_binary" "$@" || return 1
    return 0
}

cmd_desktop_launch() {
    local dry_run=0
    local launch_dir="$PWD"
    local launch_dir_set=0
    local from_app=0
    local connect_managed=0
    local session_id=""
    local data_dir="${AIDEVOPS_OPENCODE_DESKTOP_DATA_DIR:-}"
    local source_binary=""
    local -a desktop_args=()

    while (($# > 0)); do
        case "$1" in
        --dir)
            [[ $# -ge 2 ]] || { print_error "${ERR_DIR_REQUIRES_PATH}"; return 1; }
            launch_dir="$2"
            launch_dir_set=1
            shift 2
            ;;
        --session-id)
            [[ $# -ge 2 ]] || { print_error "${ERR_SESSION_ID_REQUIRES_VALUE}"; return 1; }
            session_id="$2"
            shift 2
            ;;
        --data-dir)
            [[ $# -ge 2 ]] || { print_error "--data-dir requires a path"; return 1; }
            data_dir="$2"
            shift 2
            ;;
        "${OPT_DESKTOP_SOURCE_BINARY}")
            [[ $# -ge 2 ]] || { print_error "${OPT_DESKTOP_SOURCE_BINARY} requires a path"; return 1; }
            source_binary="$2"
            shift 2
            ;;
        --from-app)
            from_app=1
            shift
            ;;
        --connect-managed)
            connect_managed=1
            shift
            ;;
        --dry-run)
            dry_run=1
            shift
            ;;
        --help | -h)
            desktop_usage
            return 0
            ;;
        --)
            shift
            desktop_args+=("$@")
            break
            ;;
        *)
            desktop_args+=("$1")
            shift
            ;;
        esac
    done

    if ! is_macos; then
        print_error "OpenCode Desktop launch is currently macOS-only"
        return 1
    fi

    local desktop_binary=""
    if ! desktop_binary=$(detect_desktop_binary "${source_binary}"); then
        print_error "OpenCode Desktop app not found. Install OpenCode.app or pass --source-binary PATH."
        return 1
    fi

    if ((from_app == 1 && launch_dir_set == 0)); then
        launch_dir="${HOME}"
    fi
    validate_launch_directory "${launch_dir}" || return 1

    launch_desktop_client "$desktop_binary" "$launch_dir" "$launch_dir_set" "$dry_run" \
        "$connect_managed" "$session_id" "$data_dir" ${desktop_args[@]+"${desktop_args[@]}"} || return 1
    return 0
}

cmd_desktop() {
    local subcommand="${1:-launch}"
    case "${subcommand}" in
    launch)
        shift || true
        cmd_desktop_launch "$@"
        ;;
    install-shortcut | install-app | install)
        shift || true
        cmd_desktop_install_shortcut "$@"
        ;;
    companion)
        shift
        python3 -B "${SCRIPT_DIR}/opencode_desktop_companion.py" "$@"
        ;;
    recovery)
        shift
        local action="${1:-}" snapshot="${2:-}"
        python3 -I "${SCRIPT_DIR}/opencode_desktop_recovery.py" "$@" || return $?
        # Only a verified managed restore warrants launch advice. An undo
        # can belong to another service; argparse also exits zero for help.
        if [[ $# == 2 && "$action" == restore && ( "$snapshot" == snap-*.sqlite || "$snapshot" == saved-*.sqlite ) ]]; then
            cmd_desktop_status
        fi
        ;;
    native-enable | native-prefer-managed | native-disable | native-updates-on | native-updates-off)
        [[ $# -eq 1 ]] || { desktop_usage; return 1; }
        python3 "${SCRIPT_DIR}/opencode_desktop_native.py" "${subcommand#native-}"
        ;;
    status)
        shift || true
        cmd_desktop_status "$@"
        ;;
    help | --help | -h)
        desktop_usage
        ;;
    *)
        cmd_desktop_launch "$@"
        ;;
    esac
    return $?
}

run_server_owner() {
    local launch_dir="$1"
    local data_dir="$2"
    local port="$3"
    local holder_status=0
    local port_status=0
    local server_status=0
    local server_url="http://127.0.0.1:${port}"
    local -a serve_args=(serve --hostname 127.0.0.1 --port "${port}" --cors oc://renderer)

    if server_port_is_occupied "${port}"; then
        print_error "Port ${port} is already in use; refusing to start an unknown or duplicate owner"
        return 1
    else
        port_status=$?
        ((port_status != 2)) || return 1
    fi
    if server_shard_has_holders "${data_dir}"; then
        print_error "Server shard already has database holders: ${data_dir}"
        return 1
    else
        holder_status=$?
        ((holder_status != 2)) || return 1
    fi

    mkdir -p "${data_dir}/opencode" || return 1
    acquire_server_lock "${data_dir}" || return 1
    trap release_server_lock EXIT
    if ! copy_auth_json "${data_dir}"; then
        release_server_lock
        trap - EXIT
        return 1
    fi
    seed_mcp_auth_json "${data_dir}"
    prewarm_opencode_data_dir "${data_dir}"
    if ! cd "${launch_dir}"; then
        release_server_lock
        trap - EXIT
        return 1
    fi

    print_info "Starting foreground OpenCode owner on ${server_url}"
    print_info "Server shard: ${data_dir}"
    export_user_tool_dirs_before_isolation
    export XDG_DATA_HOME="${data_dir}"
    export AIDEVOPS_OPENCODE_ISOLATED_DB=1
    export AIDEVOPS_OPENCODE_SERVER_OWNER=1
    trap 'forward_server_signal INT' INT
    trap 'forward_server_signal TERM' TERM
    trap 'forward_server_signal HUP' HUP
    opencode "${serve_args[@]}" &
    SERVER_CHILD_PID=$!
    wait "${SERVER_CHILD_PID}" || server_status=$?
    if kill -0 "${SERVER_CHILD_PID}" 2>/dev/null; then
        wait "${SERVER_CHILD_PID}" 2>/dev/null || true
    fi
    SERVER_CHILD_PID=""
    release_server_lock
    trap - EXIT INT TERM HUP
    return "${server_status}"
}

cmd_server() {
    local dry_run=0
    local launch_dir="$PWD"
    local port=""
    local session_id=""
    local data_dir=""
    local -a serve_args=()

    while (($# > 0)); do
        case "$1" in
        --dir)
            [[ $# -ge 2 ]] || { print_error "${ERR_DIR_REQUIRES_PATH}"; return 1; }
            launch_dir="$2"
            shift 2
            ;;
        --port)
            [[ $# -ge 2 ]] || { print_error "--port requires a value"; return 1; }
            port="$2"
            shift 2
            ;;
        --session-id)
            [[ $# -ge 2 ]] || { print_error "${ERR_SESSION_ID_REQUIRES_VALUE}"; return 1; }
            session_id="$2"
            shift 2
            ;;
        --dry-run)
            dry_run=1
            shift
            ;;
        -h | --help | help)
            usage
            return 0
            ;;
        *)
            print_error "Unknown server option: $1"
            return 1
            ;;
        esac
    done

    validate_launch_directory "${launch_dir}" || return 1
    require_opencode_cli || return 1
    reject_server_auth_environment || return 1
    [[ -n "${port}" ]] || { print_error "Server mode requires --port PORT"; return 1; }
    validate_server_port "${port}" || return 1
    if [[ -z "${session_id}" ]]; then
        session_id=$(build_project_session_id "${launch_dir}")
    fi
    data_dir=$(build_server_data_dir "${session_id}")
    serve_args=(serve --hostname 127.0.0.1 --port "${port}" --cors oc://renderer)

    if ((dry_run == 1)); then
        printf 'cd %q && TMPDIR=%q TMP=%q TEMP=%q XDG_DATA_HOME=%q AIDEVOPS_OPENCODE_ISOLATED_DB=1 AIDEVOPS_OPENCODE_SERVER_OWNER=1 opencode' "${launch_dir}" "${TMPDIR}" "${TMP}" "${TEMP}" "${data_dir}"
        printf ' %q' "${serve_args[@]}"
        printf '\n'
        return 0
    fi

    run_server_owner "${launch_dir}" "${data_dir}" "${port}"
    return $?
}

cmd_attach() {
    local server_url="${1:-}"
    local normalized_url=""
    local launch_dir="$PWD"
    local session_id=""
    local dry_run=0
    local -a attach_args=()

    if [[ "${server_url}" == "-h" || "${server_url}" == "--help" || "${server_url}" == "help" ]]; then
        usage
        return 0
    fi
    [[ -n "${server_url}" ]] || { print_error "Attach mode requires a loopback server URL"; return 1; }
    shift

    while (($# > 0)); do
        case "$1" in
        --dir)
            [[ $# -ge 2 ]] || { print_error "${ERR_DIR_REQUIRES_PATH}"; return 1; }
            launch_dir="$2"
            shift 2
            ;;
        --session)
            [[ $# -ge 2 ]] || { print_error "--session requires an ID"; return 1; }
            session_id="$2"
            shift 2
            ;;
        --dry-run)
            dry_run=1
            shift
            ;;
        -h | --help | help)
            usage
            return 0
            ;;
        *)
            print_error "Unknown attach option: $1"
            return 1
            ;;
        esac
    done

    if ! normalized_url=$(validate_loopback_url "${server_url}"); then
        return 1
    fi
    validate_launch_directory "${launch_dir}" || return 1
    require_opencode_cli || return 1
    reject_server_auth_environment || return 1
    attach_args=(attach "${normalized_url}" --dir "${launch_dir}")
    if [[ -n "${session_id}" ]]; then
        attach_args+=(--session "${session_id}")
    fi

    if ((dry_run == 1)); then
        printf 'unset XDG_DATA_HOME AIDEVOPS_OPENCODE_ISOLATED_DB AIDEVOPS_OPENCODE_SERVER_OWNER; cd %q && TMPDIR=%q TMP=%q TEMP=%q opencode' "${launch_dir}" "${TMPDIR}" "${TMP}" "${TEMP}"
        printf ' %q' "${attach_args[@]}"
        printf '\n'
        return 0
    fi

    validate_server_health "${normalized_url}" || return 1
    cd "${launch_dir}" || return 1
    unset XDG_DATA_HOME AIDEVOPS_OPENCODE_ISOLATED_DB AIDEVOPS_OPENCODE_SERVER_OWNER
    run_opencode_tui "${attach_args[@]}"
    return 1
}

maybe_managed_tui() {
    local direct="$1"
    local shared="$2"
    local tabby="$3"
    local shard="$4"
    local dry_run="$5"
    local launch_dir="$6"
    local arg_count="$7"
    local route=""
    local -a managed_args=(attach --dir "${launch_dir}")

    # Explicit shards and Tabby recovery stay direct; unsupported flags must not
    # silently create a conversation in a different database.
    ((direct == 0 && shared == 0 && tabby == 0)) || return 0
    # GH#34125: the shared server's plugin never sees this launch's local-only
    # binding, so a bound launch stays direct (plugin runs in this environment).
    vault_runtime_policy_bound && return 0
    # GH#35902 / GH#42406: OpenCode 2 runs its own background service via
    # opencode2, so skip legacy V1 opencode-service.json only when V2 will
    # actually launch (matching dispatch_isolated_or_v2_tui).
    if [[ "$(resolve_opencode_tui_profile)" == "v2" ]] && resolve_opencode_v2_bin >/dev/null 2>&1 && v2_tui_runtime_ready; then
        return 0
    fi
    [[ -z "${shard}" && -f "${HOME}/.config/aidevops/opencode-service.json" ]] || return 0
    route=$(python3 "${SCRIPT_DIR}/opencode-service-helper.py" route) || return 1
    [[ "${route}" == "managed" ]] || return 0
    if ((arg_count > 0)); then
        print_error "Managed routing rejects raw flags. Use 'managed --session ID' or --direct for original history."
        return 1
    fi
    ((dry_run == 0)) || managed_args+=(--dry-run)
    exec python3 "${SCRIPT_DIR}/opencode-service-helper.py" "${managed_args[@]}"
    return 1
}

run_shared_tui() {
    local launch_dir="$1"
    local dry_run="$2"
    shift 2
    if ((dry_run == 1)); then
        printf 'cd %q && TMPDIR=%q TMP=%q TEMP=%q' "${launch_dir}" "${TMPDIR}" "${TMP}" "${TEMP}"
        print_terminal_title_environment
        printf ' opencode'
        (($# == 0)) || printf ' %q' "$@"
        printf '\n'
        return 0
    fi
    cd "${launch_dir}" || return 1
    run_opencode_tui "$@"
    return 1
}

# consume_tabby_launch_claim <invocation-dir> [target-runtime] — print a
# recovery marker directory when the restart helper's `tabby-open` queued this
# exact session for the project directory a Tabby profile was just opened in.
# Tabby's CLI can open a named profile but cannot pass it a directory or command,
# so the helper writes a short-lived claim and the first runtime-compatible
# launch takes it (GH#42595).
consume_tabby_launch_claim() {
    local invocation_dir="$1"
    local target_runtime="${2:-v1}"
    local recovery_root="${AIDEVOPS_WORK_DIR:-${HOME}/.aidevops/.agent-workspace/work}/opencode-tabby-recovery"
    local claims_dir="${recovery_root}/launch-claims"
    local max_age="${AIDEVOPS_TABBY_LAUNCH_CLAIM_MAX_AGE:-120}"
    local here=""
    local claim=""
    local taken=""
    local directory=""
    local created=""
    local session=""
    local claim_runtime=""
    local marker_file=""
    local now=""

    [[ -d "${claims_dir}" && ! -L "${claims_dir}" && -O "${claims_dir}" ]] || return 1
    [[ ! -e "${invocation_dir}/recovery.json" ]] || return 1
    [[ "${max_age}" =~ ^[0-9]+$ ]] || max_age=120
    here=$(cd "${invocation_dir}" 2>/dev/null && pwd -P) || return 1
    now=$(date +%s)
    for claim in "${claims_dir}"/*.claim; do
        [[ -f "${claim}" && ! -L "${claim}" && -O "${claim}" ]] || continue
        directory=$(read_tabby_hold_field "${claim}" directory) || directory=""
        created=$(read_tabby_hold_field "${claim}" created) || created=""
        session=$(read_tabby_hold_field "${claim}" session_id) || session=""
        claim_runtime=$(read_tabby_hold_field "${claim}" runtime) || claim_runtime=""
        if [[ ! "${created}" =~ ^[0-9]+$ ]] || ((now - created > max_age)); then
            rm -f "${claim}"
            continue
        fi
        [[ "${directory}" == "${here}" && "${session}" =~ ^ses_[A-Za-z0-9]{1,120}$ ]] || continue
        marker_file="${recovery_root}/${session}/recovery.json"
        [[ -f "${marker_file}" && ! -L "${marker_file}" ]] || continue
        # Backward-compat with claims written before `runtime=` was added: check
        # the recovery marker so a V1 launcher never steals a V2 claim.
        if [[ -z "${claim_runtime}" ]]; then
            if grep -Eq '"runtime"[[:space:]]*:[[:space:]]*"v2"' "${marker_file}" 2>/dev/null; then
                claim_runtime="v2"
            else
                claim_runtime="v1"
            fi
        fi
        case "${claim_runtime}" in
        v1) ;;
        v2)
            [[ "${target_runtime}" == "v2" ]] || continue
            ;;
        *) continue ;;
        esac
        # rename(2) is atomic: only one concurrently starting tab wins a claim.
        taken="${claim}.taken.$$"
        mv "${claim}" "${taken}" 2>/dev/null || continue
        rm -f "${taken}"
        [[ -f "${marker_file}" ]] || continue
        printf '%s' "${recovery_root}/${session}"
        return 0
    done
    return 1
}

apply_tabby_recovery() {
    local invocation_dir="$1"
    local tabby_shell="$2"
    local launch_dir_var="$3"
    local data_dir_var="$4"
    local target_runtime="$5"
    shift 5
    local work_dir="${AIDEVOPS_WORK_DIR:-${HOME}/.aidevops/.agent-workspace/work}"
    local recovery_status=0

    # When V2 is active, try V2 recovery first so V2 markers (including V2
    # launch claims from tabby-open) resume in opencode2; if the marker is a
    # foreign V1 marker (status 4), fall through to V1 resolution so existing
    # V1 tabs still resume in isolated V1 storage.
    if [[ "${target_runtime}" == "v2" ]]; then
        local v2_data_dir=""
        v2_data_dir=$(resolve_opencode_v2_data_dir)
        if resolve_tabby_recovery "${invocation_dir}" "${work_dir}" "v2" "${v2_data_dir}"; then
            if opencode_args_contain_session "$@"; then
                print_error "Tabby recovery rejects an additional OpenCode --session argument"
                return 1
            fi
            printf -v "${launch_dir_var}" '%s' "${TABBY_RECOVERY_LAUNCH_DIR}"
            # Keep data_dir empty so dispatch_isolated_or_v2_tui routes to opencode2.
            if ((tabby_shell == 1)); then
                TABBY_RECOVERY_ARGS=(--session "${TABBY_RECOVERY_SESSION_ID}" "$@")
            fi
            return 0
        else
            recovery_status=$?
            if ((recovery_status == 3)); then
                printf -v "${launch_dir_var}" '%s' "${TABBY_RECOVERY_LAUNCH_DIR}"
                return 0
            elif ((recovery_status == 2)); then
                return 0
            elif ((recovery_status != 4)); then
                return 1
            fi
        fi
    fi

    if resolve_tabby_recovery "${invocation_dir}" "${work_dir}" "v1"; then
        if opencode_args_contain_session "$@"; then
            print_error "Tabby recovery rejects an additional OpenCode --session argument"
            return 1
        fi
        printf -v "${launch_dir_var}" '%s' "${TABBY_RECOVERY_LAUNCH_DIR}"
        printf -v "${data_dir_var}" '%s' "${TABBY_RECOVERY_DATA_DIR}"
        if ((tabby_shell == 1)); then
            TABBY_RECOVERY_ARGS=(--session "${TABBY_RECOVERY_SESSION_ID}" "$@")
        fi
    else
        recovery_status=$?
        if ((recovery_status == 3)); then
            printf -v "${launch_dir_var}" '%s' "${TABBY_RECOVERY_LAUNCH_DIR}"
            printf -v "${data_dir_var}" '%s' "${TABBY_RECOVERY_DATA_DIR}"
        elif ((recovery_status == 4)); then
            printf -v "${launch_dir_var}" '%s' "${TABBY_RECOVERY_LAUNCH_DIR}"
        else
            ((recovery_status == 2)) || return 1
        fi
    fi
    return 0
}

# A restored Tabby tab runs `exec aidevops opencode --tabby-shell`, so any
# launcher failure ends the tab's process and Tabby removes the tab, losing
# the user's handle on the saved session. Keep a login shell open instead,
# with enough context to resume manually.
print_tabby_resume_hints() {
    local saved_session="$1"
    local invocation_dir="$2"
    local marker="${invocation_dir}/recovery.json"
    local fields=""
    local marker_directory=""
    local marker_data_dir=""
    local marker_runtime=""

    print_error "Saved session: ${saved_session}"
    [[ -z "${TABBY_RECOVERY_ERROR:-}" ]] || print_error "Recovery failed: ${TABBY_RECOVERY_ERROR}"
    print_error "Retry with: cd $(printf '%q' "${invocation_dir}") && aidevops opencode --tabby-shell"
    [[ -f "${marker}" ]] && command -v node >/dev/null 2>&1 || return 0
    fields=$(node -e '
const m = JSON.parse(require("fs").readFileSync(process.argv[1], "utf8"));
const ok = (v) => typeof v === "string" && v.startsWith("/") && !/[\x00-\x1f]/.test(v);
const rt = m.runtime === "v2" ? "v2" : "v1";
if (ok(m.directory) && ok(m.data_dir)) process.stdout.write(m.directory + "\t" + m.data_dir + "\t" + rt);
' "${marker}" 2>/dev/null) || return 0
    IFS=$'\t' read -r marker_directory marker_data_dir marker_runtime <<<"${fields}"
    [[ -n "${marker_directory}" && -n "${marker_data_dir}" ]] || return 0
    if [[ "${marker_runtime}" == "v2" ]]; then
        print_error "Manual resume: cd $(printf '%q' "${marker_directory}") && opencode2 --session ${saved_session}"
    else
        print_error "Manual resume: cd $(printf '%q' "${marker_directory}") && XDG_DATA_HOME=$(printf '%q' "${marker_data_dir}") AIDEVOPS_OPENCODE_ISOLATED_DB=1 opencode --session ${saved_session}"
    fi
    return 0
}

keep_tabby_tab_open() {
    local tabby_shell="$1"
    local dry_run="$2"
    local invocation_dir="$3"
    local login_shell=""
    local saved_session=""

    ((tabby_shell == 1 && dry_run == 0)) || return 1
    login_shell=$(resolve_tabby_login_shell) || return 1
    saved_session=$(basename "${invocation_dir}")
    print_error "Tabby session restore failed; keeping this tab open."
    if [[ "${saved_session}" == ses_* ]]; then
        print_tabby_resume_hints "${saved_session}" "${invocation_dir}"
    fi
    cd "${HOME}" || return 1
    exec "${login_shell}" -l
    return 1
}

dispatch_isolated_or_v2_tui() {
    local launch_dir="$1"
    local data_dir="$2"
    local session_id="$3"
    local tabby_shell="$4"
    local dry_run="$5"
    shift 5
    local v2_bin=""

    # OpenCode 2 isolated profile handoff (GH#35902, GH#42406): delegate to
    # opencode2 unless an explicit V1 shard or V1 Tabby recovery data_dir was
    # resolved, or implicit default V2 is not yet configured (auth + model).
    if [[ -z "${data_dir}" && -z "${session_id}" ]] && [[ "$(resolve_opencode_tui_profile)" == "v2" ]]; then
        if v2_bin=$(resolve_opencode_v2_bin); then
            if v2_tui_runtime_ready; then
                run_v2_tui "${v2_bin}" "${launch_dir}" "${tabby_shell}" "${dry_run}" "$@"
                return $?
            fi
            print_info "OpenCode V2 not ready (${V2_NOT_READY_REASON}); falling back to V1. Run 'aidevops opencode-runtime status' for V2 setup." >&2
        fi
    fi
    if [[ -z "${session_id}" ]]; then
        session_id=$(build_project_session_id "${launch_dir}")
    fi
    if [[ -z "${data_dir}" ]]; then
        data_dir=$(build_session_data_dir "${session_id}")
    fi
    run_isolated_tui "${launch_dir}" "${data_dir}" "${tabby_shell}" "${dry_run}" "$@"
    return $?
}

cmd_tui_launch() {
    local use_shared_db=0
    local direct=0
    local tabby_shell=0
    local dry_run=0
    local launch_dir="$PWD"
    local invocation_dir="$PWD"
    local claimed_marker=""
    local session_id=""
    local data_dir=""
    local -a opencode_args=()

    while (($# > 0)); do
        case "$1" in
        --direct)
            direct=1
            shift
            ;;
        --shared-db)
            use_shared_db=1
            shift
            ;;
        --dir)
            [[ $# -ge 2 ]] || { print_error "${ERR_DIR_REQUIRES_PATH}"; return 1; }
            launch_dir="$2"
            shift 2
            ;;
        --session-id)
            [[ $# -ge 2 ]] || { print_error "${ERR_SESSION_ID_REQUIRES_VALUE}"; return 1; }
            session_id="$2"
            shift 2
            ;;
        --tabby-shell)
            tabby_shell=1
            shift
            ;;
        --dry-run)
            dry_run=1
            shift
            ;;
        -h | --help | help)
            usage
            return 0
            ;;
        --)
            shift
            opencode_args+=("$@")
            break
            ;;
        *)
            opencode_args+=("$1")
            shift
            ;;
        esac
    done

    validate_launch_directory "${launch_dir}" || return 1
    require_opencode_cli || return 1
    claim_terminal_title_ownership
    tabby_shell=$(tabby_shell_mode "${tabby_shell}" "${use_shared_db}")
    maybe_managed_tui "${direct}" "${use_shared_db}" "${tabby_shell}" "${session_id}" \
        "${dry_run}" "${launch_dir}" "${#opencode_args[@]}" || return 1
    if ((tabby_shell == 1 && use_shared_db == 1)); then
        print_error "--tabby-shell requires aidevops isolated OpenCode storage"
        return 1
    fi
    # ${arr[@]+...}: bash 3.2 (macOS /bin/bash) treats an empty array as unbound.
    if ((use_shared_db == 0)); then
        local target_runtime=""
        target_runtime=$(effective_opencode_tui_runtime "${session_id}")
        if ((tabby_shell == 1 && dry_run == 0)) && ! opencode_args_contain_session ${opencode_args[@]+"${opencode_args[@]}"}; then
            claimed_marker=$(consume_tabby_launch_claim "${invocation_dir}" "${target_runtime}") && invocation_dir="${claimed_marker}"
        fi
        TABBY_RECOVERY_ARGS=(${opencode_args[@]+"${opencode_args[@]}"})
        if ! apply_tabby_recovery "${invocation_dir}" "${tabby_shell}" launch_dir data_dir "${target_runtime}" ${opencode_args[@]+"${opencode_args[@]}"}; then
            keep_tabby_tab_open "${tabby_shell}" "${dry_run}" "${invocation_dir}"
            return 1
        fi
        opencode_args=(${TABBY_RECOVERY_ARGS[@]+"${TABBY_RECOVERY_ARGS[@]}"})
    fi
    if ! validate_launch_directory "${launch_dir}"; then
        keep_tabby_tab_open "${tabby_shell}" "${dry_run}" "${invocation_dir}"
        return 1
    fi
    if ((use_shared_db == 1)); then
        run_shared_tui "${launch_dir}" "${dry_run}" ${opencode_args[@]+"${opencode_args[@]}"}
        return $?
    fi
    dispatch_isolated_or_v2_tui "${launch_dir}" "${data_dir}" "${session_id}" "${tabby_shell}" "${dry_run}" ${opencode_args[@]+"${opencode_args[@]}"}
    return $?
}

run_conversation_session() {
    local canonical_overlay="$1"
    local canonical_dir="$2"
    local opencode_binary="$3"
    local data_dir=""
    local runtime_root=""
    local config_directory=""
    local config_file=""
    local conversation_status=0
    local -a runtime_environment=()

    create_conversation_runtime "${canonical_overlay}" runtime_root || {
        print_error "Could not create the private conversation runtime"
        return 1
    }
    trap 'cleanup_conversation_runtime "${runtime_root}" >/dev/null 2>&1 || true' EXIT
    data_dir="${runtime_root}/data"
    config_directory="${runtime_root}/config/opencode"
    config_file="${config_directory}/opencode.json"
    if ! copy_auth_json "${data_dir}"; then
        cleanup_conversation_runtime "${runtime_root}" || true
        trap - EXIT
        return 1
    fi
    runtime_environment=(
        "PATH=${PATH}"
        "HOME=${runtime_root}/home"
        "TMPDIR=${runtime_root}/tmp"
        "TMP=${runtime_root}/tmp"
        "TEMP=${runtime_root}/tmp"
        "XDG_CACHE_HOME=${runtime_root}/cache"
        "XDG_CONFIG_HOME=${runtime_root}/config"
        "XDG_DATA_HOME=${data_dir}"
        "XDG_STATE_HOME=${runtime_root}/state"
        "AIDEVOPS_TEMP_DIR=${runtime_root}/tmp"
        "AIDEVOPS_CONVERSATION_PROJECT_ROOT=${canonical_dir}"
        "AIDEVOPS_CONVERSATION_RUNTIME_ROOT=${runtime_root}"
        "AIDEVOPS_OPENCODE_ISOLATED_DB=1"
        "AIDEVOPS_SESSION_ORIGIN=conversation"
        "AIDEVOPS_TEAM_INTERFACE_OVERLAY=${canonical_overlay}"
        "OPENCODE_CONFIG=${config_file}"
        "OPENCODE_CONFIG_DIR=${config_directory}"
        "OPENCODE_DISABLE_AUTOCOMPACT=1"
        "OPENCODE_DISABLE_AUTOUPDATE=1"
        "OPENCODE_DISABLE_CLAUDE_CODE=1"
        "OPENCODE_DISABLE_CLAUDE_CODE_PROMPT=1"
        "OPENCODE_DISABLE_CLAUDE_CODE_SKILLS=1"
        "OPENCODE_DISABLE_DEFAULT_PLUGINS=1"
        "OPENCODE_DISABLE_EXTERNAL_SKILLS=1"
        "OPENCODE_DISABLE_LSP_DOWNLOAD=1"
        "OPENCODE_DISABLE_MODELS_FETCH=1"
        "OPENCODE_DISABLE_PROJECT_CONFIG=1"
        "OPENCODE_DISABLE_SHARE=1"
    )
    # env -i must not discard the operator binding or re-enable host telemetry.
    if vault_runtime_policy_bound; then
        runtime_environment+=("AIDEVOPS_RUNTIME_POLICY=local-only" "OTEL_SDK_DISABLED=true"
            "OTEL_TRACES_EXPORTER=none" "OTEL_METRICS_EXPORTER=none" "OTEL_LOGS_EXPORTER=none")
    fi
    [[ -n "${USER:-}" ]] && runtime_environment+=("USER=${USER}")
    [[ -n "${LOGNAME:-}" ]] && runtime_environment+=("LOGNAME=${LOGNAME}")
    [[ -n "${SHELL:-}" ]] && runtime_environment+=("SHELL=${SHELL}")
    [[ -n "${TERM:-}" ]] && runtime_environment+=("TERM=${TERM}")
    [[ -n "${LANG:-}" ]] && runtime_environment+=("LANG=${LANG}")
    [[ -n "${LC_ALL:-}" ]] && runtime_environment+=("LC_ALL=${LC_ALL}")
    if ! verify_conversation_effective_config \
        "${canonical_overlay}" "${opencode_binary}" "${canonical_dir}" \
        "${runtime_environment[@]}"; then
        cleanup_conversation_runtime "${runtime_root}" || true
        trap - EXIT
        return 1
    fi

    if ! cd "${canonical_dir}"; then
        cleanup_conversation_runtime "${runtime_root}" || true
        trap - EXIT
        return 1
    fi
    env -i "${runtime_environment[@]}" "${opencode_binary}" acp --cwd "${canonical_dir}" || conversation_status=$?
    cleanup_conversation_runtime "${runtime_root}" || {
        ((conversation_status != 0)) || conversation_status=1
    }
    trap - EXIT
    return "${conversation_status}"
}

cmd_conversation() {
    local dry_run=0
    local launch_dir=""
    local overlay_path=""
    local canonical_dir=""
    local canonical_overlay=""
    local overlay_digest=""
    local opencode_binary=""
    local -a acp_args=()

    while (($# > 0)); do
        local option="$1"
        case "${option}" in
        --dir)
            [[ $# -ge 2 ]] || { print_error "${ERR_DIR_REQUIRES_PATH}"; return 1; }
            local dir_value="$2"
            launch_dir="${dir_value}"
            shift 2
            ;;
        --overlay)
            [[ $# -ge 2 ]] || { print_error "--overlay requires a path"; return 1; }
            local overlay_value="$2"
            overlay_path="${overlay_value}"
            shift 2
            ;;
        --dry-run)
            dry_run=1
            shift
            ;;
        --auto)
            print_error "Restricted conversation mode rejects --auto"
            return 1
            ;;
        --)
            print_error "Restricted conversation mode rejects argument passthrough"
            return 1
            ;;
        -h | --help | help)
            usage
            return 0
            ;;
        *)
            print_error "Unknown restricted conversation option: ${option}"
            return 1
            ;;
        esac
    done

    [[ -n "${launch_dir}" ]] || { print_error "Restricted conversation mode requires --dir PATH"; return 1; }
    [[ -n "${overlay_path}" ]] || { print_error "Restricted conversation mode requires --overlay FILE"; return 1; }
    reject_conversation_environment || return 1
    require_opencode_cli || return 1
    require_node_cli || return 1
    opencode_binary=$(command -v opencode) || return 1
    canonical_dir=$(canonical_conversation_directory "${launch_dir}") || return 1
    canonical_overlay=$(canonical_conversation_overlay "${overlay_path}") || return 1
    overlay_digest=$(validate_conversation_overlay "${canonical_overlay}" "conversation_read_only_v1") || return 1
    acp_args=(acp --cwd "${canonical_dir}")

    if ((dry_run == 1)); then
        printf 'cd %q && env -i HOME=%q XDG_CONFIG_HOME=%q XDG_CACHE_HOME=%q XDG_STATE_HOME=%q XDG_DATA_HOME=%q OPENCODE_CONFIG=%q OPENCODE_CONFIG_DIR=%q OPENCODE_DISABLE_AUTOCOMPACT=1 OPENCODE_DISABLE_AUTOUPDATE=1 OPENCODE_DISABLE_CLAUDE_CODE=1 OPENCODE_DISABLE_CLAUDE_CODE_PROMPT=1 OPENCODE_DISABLE_CLAUDE_CODE_SKILLS=1 OPENCODE_DISABLE_DEFAULT_PLUGINS=1 OPENCODE_DISABLE_EXTERNAL_SKILLS=1 OPENCODE_DISABLE_LSP_DOWNLOAD=1 OPENCODE_DISABLE_MODELS_FETCH=1 OPENCODE_DISABLE_PROJECT_CONFIG=1 OPENCODE_DISABLE_SHARE=1 AIDEVOPS_OPENCODE_ISOLATED_DB=1 AIDEVOPS_SESSION_ORIGIN=conversation AIDEVOPS_TEAM_INTERFACE_OVERLAY=%q %q' \
            "${canonical_dir}" "<private-home>" "<private-config>" "<private-cache>" \
            "<private-state>" "<private-data>" "<private-config>/opencode.json" \
            "<private-config>" "<validated-overlay:${overlay_digest}>" "${opencode_binary}"
        printf ' %q' "${acp_args[@]}"
        printf '\n'
        return 0
    fi

    run_conversation_session "${canonical_overlay}" "${canonical_dir}" "${opencode_binary}"
    return $?
}

_REMOTE_ACP_PROFILE="v1"
_REMOTE_ACP_BINARY=""

remote_runtime_anchor_profile() {
	local runtime_anchor="$1"
	local marker="${runtime_anchor}/buzz-runtime-anchor-v1.json"
	local anchor_profile=""
	if [[ -f "$marker" && ! -L "$marker" ]]; then
		anchor_profile=$(jq -r '.opencode_profile // "v1"' "$marker" 2>/dev/null || true)
	fi
	if [[ "$anchor_profile" == "v2" ]]; then
		printf 'v2'
		return 0
	fi
	printf 'v1'
	return 0
}

resolve_remote_interactive_acp_runtime() {
    local runtime_anchor="$1"
    local model_pin="${2:-}"
    local v2_bin=""
    local anchor_profile=""
    local use_v2=0
    local -a readiness_args=(--acp)
    [[ -z "${model_pin}" ]] || readiness_args+=(--model "${model_pin}")
    _REMOTE_ACP_PROFILE="v1"
    _REMOTE_ACP_BINARY=""

    # GH#43210: V2-anchored Buzz runtimes (opencode_profile=v2) run on opencode2 acp
    # with their pinned opencode-config; V1-anchored runtimes stay on V1 so V1 canaries
    # and AIDEVOPS_OPENCODE_PROFILE=v1 rollbacks remain valid.
    if [[ -n "${runtime_anchor}" ]]; then
        anchor_profile=$(remote_runtime_anchor_profile "${runtime_anchor}")
        if [[ "${anchor_profile}" == "v2" ]]; then
            if [[ "${AIDEVOPS_OPENCODE_PROFILE:-}" == "v1" ]]; then
                print_error "Remote ACP refused: V2-anchored Buzz runtime cannot run under AIDEVOPS_OPENCODE_PROFILE=v1; re-pin under v1 or unset AIDEVOPS_OPENCODE_PROFILE" >&2
                return 1
            fi
            use_v2=1
        fi
    elif [[ "$(resolve_opencode_tui_profile)" == "v2" ]]; then
        use_v2=1
    fi

    if ((use_v2 == 1)); then
        if v2_bin=$(resolve_opencode_v2_bin); then
            case "${v2_bin}" in
            */runtimes/opencode-v2/node_modules/*) v2_bin="" ;;
            esac
        fi
        if [[ -n "${v2_bin}" ]]; then
            # Even an explicit v2 selection cannot bypass remote authorization.
            local readiness_rc=0
            if [[ -n "${runtime_anchor}" ]]; then
                _REMOTE_ACP_ROUTE=$(AIDEVOPS_OPENCODE_V2_CONFIG_HOME="${runtime_anchor}/opencode-config" \
                    python3 "${SCRIPT_DIR}/opencode-runtime-profile.py" v2-readiness "${readiness_args[@]}") || readiness_rc=$?
            else
                _REMOTE_ACP_ROUTE=$(python3 "${SCRIPT_DIR}/opencode-runtime-profile.py" v2-readiness "${readiness_args[@]}") || readiness_rc=$?
            fi
            if ((readiness_rc == 0)) && [[ -n "${_REMOTE_ACP_ROUTE}" ]]; then
                _REMOTE_ACP_PROFILE="v2"
                _REMOTE_ACP_BINARY="${v2_bin}"
                return 0
            fi
            print_error "Remote ACP refused: ${_REMOTE_ACP_ROUTE:-cannot verify V2 route}. Select V1 explicitly for rollback." >&2
            return 1
        elif [[ "${AIDEVOPS_OPENCODE_PROFILE:-}" == v2 || "${anchor_profile}" == v2 ]]; then
            print_error "OpenCode V2 runtime requested, but opencode2 shim is unavailable" >&2
            return 1
        fi
    fi

    # GH#42798: only the V2 proxy can apply and verify a pin; never ignore one.
    if [[ -n "${model_pin}" ]]; then
        print_error "Remote ACP refused: model pin ${model_pin} requires the OpenCode V2 remote runtime (unpin with: aidevops buzz model-pin unset --member NAME)" >&2
        return 1
    fi

    require_opencode_cli || return 1
    _REMOTE_ACP_BINARY=$(command -v opencode) || return 1
    _REMOTE_ACP_PROFILE="v1"
    return 0
}

run_remote_interactive_session() {
    local canonical_overlay="$1"
    local canonical_dir="$2"
	local session_id="$3"
	local opencode_binary="$4"
	local runtime_anchor="$5"
	local reply_channel="$6"
	local acp_profile="${7:-v1}"
	local data_dir=""

	if [[ "${acp_profile}" == "v2" ]]; then
		cd "${canonical_dir}" || return 1
		if [[ -n "${runtime_anchor}" ]]; then
			export XDG_CONFIG_HOME="${runtime_anchor}/opencode-config"
			export AIDEVOPS_OPENCODE_V2_CONFIG_HOME="${runtime_anchor}/opencode-config"
			export AIDEVOPS_REMOTE_RUNTIME_ANCHOR="${runtime_anchor}"
		fi
		export AIDEVOPS_REMOTE_ACP_ROUTE="${_REMOTE_ACP_ROUTE}"
		export AIDEVOPS_SESSION_ORIGIN=interactive
		export AIDEVOPS_REMOTE_INTERFACE=1
		export AIDEVOPS_REMOTE_PROJECT_ROOT="${canonical_dir}"
		export AIDEVOPS_REMOTE_REPLY_CHANNEL="${reply_channel}"
		export AIDEVOPS_TEAM_INTERFACE_OVERLAY="${canonical_overlay}"
		export OPENCODE_DISABLE_AUTOUPDATE=1
		export OPENCODE_DISABLE_SHARE=1
		# GH#43457: Buzz V2 ACP runs against an immutable bundle and recycles
		# via team-interface-acp-cwd-proxy.mjs on bundle updates; live module
		# file watchers add ~360-380 synchronous registrations on cold start.
		export OPENCODE_DISABLE_FILEWATCHER=1
		# OpenCode V2 `acp` rejects V1's `--cwd` flag; cwd is bound via process
		# cwd and team-interface-acp-cwd-proxy.mjs JSON-RPC session params.
		exec node "${SCRIPT_DIR}/team-interface-acp-cwd-proxy.mjs" --cwd "${canonical_dir}" \
			--no-publish -- "${opencode_binary}" acp
		return 1
	fi

    data_dir=$(build_session_data_dir "buzz-${session_id}") || return 1
    mkdir -p "${data_dir}/opencode" || return 1
    copy_auth_json "${data_dir}" || return 1
    prewarm_opencode_data_dir "${data_dir}"
    cd "${canonical_dir}" || return 1
	export XDG_DATA_HOME="${data_dir}"
	if [[ -n "$runtime_anchor" ]]; then
		export XDG_CONFIG_HOME="${runtime_anchor}/opencode-config"
		export AIDEVOPS_REMOTE_RUNTIME_ANCHOR="$runtime_anchor"
	fi
    export AIDEVOPS_OPENCODE_ISOLATED_DB=1
    export AIDEVOPS_SESSION_ORIGIN=interactive
    export AIDEVOPS_REMOTE_INTERFACE=1
    export AIDEVOPS_REMOTE_PROJECT_ROOT="${canonical_dir}"
    export AIDEVOPS_REMOTE_REPLY_CHANNEL="${reply_channel}"
    export AIDEVOPS_TEAM_INTERFACE_OVERLAY="${canonical_overlay}"
    export OPENCODE_DISABLE_AUTOUPDATE=1
    export OPENCODE_DISABLE_SHARE=1
    exec "${opencode_binary}" acp --cwd "${canonical_dir}"
    return 1
}

# GH#42798: one member's exact provider/model; verified at launch, never a fallback.
validate_remote_model_pin() {
	local pin="$1"
	if [[ ! "${pin}" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*/[A-Za-z0-9][A-Za-z0-9._:@+/-]*$ ]]; then
		print_error "--model-pin must be a full provider/model ID"
		return 1
	fi
	printf '%s\n' "${pin}"
	return 0
}

print_remote_interactive_dry_run() {
	local acp_profile="$1"
	local canonical_dir="$2"
	local reply_channel="$3"
	local overlay_digest="$4"
	local opencode_binary="$5"
	local runtime_anchor="$6"
	local model_pin="${7:-}"
	local redacted_overlay="<validated-overlay:${overlay_digest}>"

	[[ -z "${model_pin}" ]] || printf 'model-pin: %s (verified route; applied by the ACP route guard)\n' "${model_pin}"
	if [[ "${acp_profile}" == "v2" ]]; then
		if [[ -n "${runtime_anchor}" ]]; then
			printf 'cd %q && XDG_CONFIG_HOME=%q AIDEVOPS_REMOTE_RUNTIME_ANCHOR=%q AIDEVOPS_SESSION_ORIGIN=interactive AIDEVOPS_REMOTE_INTERFACE=1 AIDEVOPS_REMOTE_PROJECT_ROOT=%q AIDEVOPS_REMOTE_REPLY_CHANNEL=%q AIDEVOPS_TEAM_INTERFACE_OVERLAY=%q OPENCODE_DISABLE_AUTOUPDATE=1 OPENCODE_DISABLE_SHARE=1 OPENCODE_DISABLE_FILEWATCHER=1 %q acp\n' \
				"${canonical_dir}" "<pinned-runtime-config>" "<pinned-runtime-anchor>" \
				"${canonical_dir}" "${reply_channel}" "${redacted_overlay}" "${opencode_binary}"
			return 0
		fi
		printf 'cd %q && AIDEVOPS_SESSION_ORIGIN=interactive AIDEVOPS_REMOTE_INTERFACE=1 AIDEVOPS_REMOTE_PROJECT_ROOT=%q AIDEVOPS_REMOTE_REPLY_CHANNEL=%q AIDEVOPS_TEAM_INTERFACE_OVERLAY=%q OPENCODE_DISABLE_AUTOUPDATE=1 OPENCODE_DISABLE_SHARE=1 OPENCODE_DISABLE_FILEWATCHER=1 %q acp\n' \
			"${canonical_dir}" "${canonical_dir}" "${reply_channel}" \
			"${redacted_overlay}" "${opencode_binary}"
		return 0
	fi
	printf 'cd %q && XDG_DATA_HOME=%q XDG_CONFIG_HOME=%q AIDEVOPS_OPENCODE_ISOLATED_DB=1 AIDEVOPS_SESSION_ORIGIN=interactive AIDEVOPS_REMOTE_INTERFACE=1 AIDEVOPS_REMOTE_RUNTIME_ANCHOR=%q AIDEVOPS_REMOTE_PROJECT_ROOT=%q AIDEVOPS_REMOTE_REPLY_CHANNEL=%q AIDEVOPS_TEAM_INTERFACE_OVERLAY=%q OPENCODE_DISABLE_AUTOUPDATE=1 OPENCODE_DISABLE_SHARE=1 %q acp --cwd %q\n' \
		"${canonical_dir}" "<persistent-buzz-agent-shard>" "${runtime_anchor:+<pinned-runtime-config>}" \
		"${runtime_anchor:+<pinned-runtime-anchor>}" "${canonical_dir}" "${reply_channel}" \
		"${redacted_overlay}" "${opencode_binary}" "${canonical_dir}"
	return 0
}

cmd_remote_interactive() {
    local dry_run=0
    local launch_dir=""
    local overlay_path=""
    local session_id=""
    local canonical_dir=""
    local canonical_overlay=""
	local overlay_digest=""
	local opencode_binary=""
	local runtime_anchor=""
	local anchor_status=0
	local reply_channel="envelope"
	local model_pin=""

    while (($# > 0)); do
        local option="$1"
        case "${option}" in
        --dir)
            [[ $# -ge 2 ]] || { print_error "${ERR_DIR_REQUIRES_PATH}"; return 1; }
            launch_dir="$2"
            shift 2
            ;;
        --overlay)
            [[ $# -ge 2 ]] || { print_error "--overlay requires a path"; return 1; }
            overlay_path="$2"
            shift 2
            ;;
        --session-id)
            [[ $# -ge 2 ]] || { print_error "${ERR_SESSION_ID_REQUIRES_VALUE}"; return 1; }
            session_id="$2"
            shift 2
            ;;
        --reply-channel)
            # GH#40868: envelope (Buzz 0.5 proxy publishes) or buzz-tools
            # (Buzz 0.7+ plugin registers Buzz's own tools).
            [[ $# -ge 2 ]] || { print_error "--reply-channel requires envelope or buzz-tools"; return 1; }
            local reply_value="$2"
            case "${reply_value}" in
            envelope | buzz-tools) reply_channel="${reply_value}" ;;
            *)
                print_error "--reply-channel must be envelope or buzz-tools"
                return 1
                ;;
            esac
            shift 2
            ;;
        --model-pin)
            local pin_value="${2:-}"
            model_pin=$(validate_remote_model_pin "${pin_value}") || return 1
            shift 2
            ;;
        --dry-run)
            dry_run=1
            shift
            ;;
        -h | --help | help)
            usage
            return 0
            ;;
        *)
            print_error "Unknown remote interactive option: ${option}"
            return 1
            ;;
        esac
    done

    [[ -n "${launch_dir}" ]] || { print_error "Remote interactive mode requires --dir PATH"; return 1; }
    [[ -n "${overlay_path}" ]] || { print_error "Remote interactive mode requires --overlay FILE"; return 1; }
    [[ -n "${session_id}" ]] || { print_error "Remote interactive mode requires --session-id ID"; return 1; }
    reject_remote_interactive_environment || return 1
    require_node_cli || return 1
    canonical_dir=$(canonical_conversation_directory "${launch_dir}") || return 1
    canonical_overlay=$(canonical_conversation_overlay "${overlay_path}") || return 1
	overlay_digest=$(validate_conversation_overlay \
		"${canonical_overlay}" "remote_interactive_v1") || return 1
	runtime_anchor=$(resolve_remote_runtime_anchor) || anchor_status=$?
	case "$anchor_status" in
	0) ;;
	2)
		if [[ "${AIDEVOPS_REMOTE_REQUIRE_PINNED_RUNTIME:-}" == "1" ]]; then
			print_error "Remote interactive runtime requires an installed immutable anchor"
			return 1
		fi
		;;
	*) return 1 ;;
	esac

	resolve_remote_interactive_acp_runtime "$runtime_anchor" "$model_pin" || return 1
	opencode_binary="${_REMOTE_ACP_BINARY}"
	local acp_profile="${_REMOTE_ACP_PROFILE}"

	if ((dry_run == 1)); then
		print_remote_interactive_dry_run "${acp_profile}" "${canonical_dir}" \
			"${reply_channel}" "${overlay_digest}" "${opencode_binary}" "${runtime_anchor}" "${model_pin}"
		return 0
	fi

	run_remote_interactive_session \
		"${canonical_overlay}" "${canonical_dir}" "${session_id}" "${opencode_binary}" "$runtime_anchor" "$reply_channel" "$acp_profile"
    return $?
}

main() {
    aidevops_init_temp_workspace || { print_error "Could not initialize aidevops temporary workspace"; return 1; }
    prepend_aidevops_gh_shim || return 1
    TMPDIR="${TMPDIR:-${TMP:-${TEMP:-/tmp}}}"
    TMP="${TMP:-$TMPDIR}"
    TEMP="${TEMP:-$TMPDIR}"
    export TMPDIR TMP TEMP
    # GH#34125: attach/managed/desktop run the plugin in a server or app process
    # that does not carry this launch's binding; refuse instead of silently
    # running unbound.
    local session_route="${1:-}"
    if [[ "${session_route}" == "desktop" || "${session_route}" == "rune" ]]; then
        case "${2:-launch}" in
        status | install | install-app | install-shortcut | help | --help | -h) session_route="" ;;
        native-enable | native-prefer-managed | native-disable | native-updates-on | native-updates-off | recovery)
            if [[ "${session_route}" == "desktop" ]]; then
                session_route=""
            fi
            ;;
        esac
    fi
    case "${session_route}" in
    managed | attach | desktop | rune)
        if vault_runtime_policy_bound; then
            print_error "VAULT_POLICY_DENIED: AIDEVOPS_RUNTIME_POLICY binds this launch to local AI, but '${1}' would run in a process without that binding. Launch a direct session instead: AIDEVOPS_RUNTIME_POLICY=local-only aidevops opencode --direct"
            return 64
        fi
        ;;
    esac
    case "${1:-}" in
    service)
        shift
        python3 "${SCRIPT_DIR}/opencode-service-helper.py" "$@"
        return $?
        ;;
    managed)
        shift
        exec python3 "${SCRIPT_DIR}/opencode-service-helper.py" attach "$@"
        return 1
        ;;
    conversation)
        shift || true
        cmd_conversation "$@"
        return $?
        ;;
    remote-interactive)
        shift || true
        cmd_remote_interactive "$@"
        return $?
        ;;
    desktop)
        shift || true
        cmd_desktop "$@"
        return $?
        ;;
    rune)
        shift || true
        exec "${SCRIPT_DIR}/opencode-rune-launcher.sh" "$@"
        return 1
        ;;
    server)
        shift || true
        cmd_server "$@"
        return $?
        ;;
    attach)
        shift || true
        cmd_attach "$@"
        return $?
        ;;
    *)
        cmd_tui_launch "$@"
        return $?
        ;;
    esac
}

main "$@"
