#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
# chat-agent-helper.sh - AI team member in chat channels, one OpenCode session per channel
#
# A profile is one chat account (e.g. Nextcloud Talk user "Team AI") served by one
# sandboxed `opencode serve` plus one bridge daemon (chat-agent-bridge.mjs), both kept
# alive by launchd so they survive crashes and reboots.
#
# Usage:
#   chat-agent-helper.sh setup <profile>              # Write a config template to edit
#   chat-agent-helper.sh install <profile>            # Install + start launchd jobs
#   chat-agent-helper.sh uninstall <profile>          # Stop + remove launchd jobs (keeps state)
#   chat-agent-helper.sh start|stop|restart <profile> [server|bridge]
#   chat-agent-helper.sh status [profile]             # Jobs, health, upgrades, adapter, turns
#   chat-agent-helper.sh rooms <profile>              # Channel -> session map
#   chat-agent-helper.sh migrate-sessions <profile> [--dry-run] [--source PATH] [--include-children|--no-children]
#   chat-agent-helper.sh attach <profile> <room-text> # Print the command to open a channel's session
#   chat-agent-helper.sh reconcile <profile>          # Run the room provisioner + poll now
#   chat-agent-helper.sh post <profile> <channel> <file|->  # Post as the agent (handoff; session gets it as context)
#   chat-agent-helper.sh logs <profile> [server|bridge] [lines]
#   chat-agent-helper.sh doctor <profile>             # Validate config, secrets, auth, sandbox, server
#   chat-agent-helper.sh sandbox-profile <profile>    # Print the generated sandbox-exec profile
#   chat-agent-helper.sh run-server|run-bridge <profile>  # launchd entry points
#
# Config: ~/.config/aidevops/chat-agent/<profile>.json (no secrets: it names secret keys).
# State:  ~/.aidevops/.agent-workspace/chat-agent/<profile>/
# Docs:   services/communications/chat-agent.md

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)" || exit
# shellcheck source=./shared-constants.sh
source "${SCRIPT_DIR}/shared-constants.sh"

set -euo pipefail

CHAT_AGENT_CONFIG_DIR="${XDG_CONFIG_HOME:-$HOME/.config}/aidevops/chat-agent"
CHAT_AGENT_DATA_ROOT="$HOME/.aidevops/.agent-workspace/chat-agent"
CHAT_AGENT_LABEL_PREFIX="sh.aidevops.chat-agent"
CHAT_AGENT_LAUNCH_DIR="$HOME/Library/LaunchAgents"

_die() {
	local msg="$1"
	print_error "$msg"
	exit 1
}

_valid_profile() {
	local profile="$1"
	[[ "$profile" =~ ^[a-z0-9][a-z0-9-]{0,40}$ ]] || _die "invalid profile name '${profile}' (lowercase letters, digits, hyphens)"
	return 0
}

_config_file() {
	local profile="$1"
	printf '%s/%s.json\n' "$CHAT_AGENT_CONFIG_DIR" "$profile"
	return 0
}

_data_dir() {
	local profile="$1"
	printf '%s/%s\n' "$CHAT_AGENT_DATA_ROOT" "$profile"
	return 0
}

_cfg() {
	local profile="$1"
	local query="$2"
	jq -r "$query // empty" "$(_config_file "$profile")"
	return 0
}

_require_config() {
	local profile="$1"
	_valid_profile "$profile"
	local file
	file="$(_config_file "$profile")"
	[[ -f "$file" ]] || _die "no config at ${file}; run: chat-agent-helper.sh setup ${profile}"
	jq -e . "$file" >/dev/null || _die "config ${file} is not valid JSON"
	return 0
}

_label() {
	local profile="$1"
	local role="$2"
	printf '%s-%s-%s\n' "$CHAT_AGENT_LABEL_PREFIX" "$profile" "$role"
	return 0
}

_server_url() {
	local profile="$1"
	printf 'http://127.0.0.1:%s\n' "$(_cfg "$profile" '.opencode.port')"
	return 0
}

_password_file() {
	local profile="$1"
	printf '%s/server-password\n' "$(_data_dir "$profile")"
	return 0
}

_runtime() {
	local profile="$1" runtime
	runtime="$(_cfg "$profile" '.opencode.runtime')"
	if [[ -z "$runtime" ]]; then
		runtime="$(python3 "$SCRIPT_DIR/opencode-runtime-profile.py" selected)" || return 1
	fi
	case "$runtime" in
	v1 | v2) printf '%s\n' "$runtime" ;;
	*) _die "opencode.runtime must be v1 or v2" ;;
	esac
	return 0
}

_runtime_bin() {
	local profile="$1" runtime="${2:-}" binary candidate
	runtime="${runtime:-$(_runtime "$profile")}" || return 1
	binary="$(python3 "$SCRIPT_DIR/opencode-runtime-profile.py" get "$runtime" binary)" || return 1
	if [[ "$runtime" == v1 ]]; then
		# Setup may keep V1 as opencode1 and redirect opencode to V2.
		while IFS= read -r candidate; do
			if [[ "$(python3 "$SCRIPT_DIR/opencode-runtime-profile.py" installed "$candidate")" == v1 ]]; then
				printf '%s\n' "$candidate"
				return 0
			fi
		done < <(PATH="$HOME/.local/bin:$PATH" type -aP opencode1 "$binary" 2>/dev/null)
		return 1
	fi
	# Prefer the managed shim even when invoked from an old Homebrew-first plist.
	PATH="$HOME/.local/bin:$PATH" command -v "$binary" || return 1
	return 0
}

# Prints the OpenCode server version, or nothing. Credentials go via curl config on
# stdin so they never appear in the process list.
_server_health() {
	local profile="$1"
	local pwfile pw="" runtime route=/global/health
	runtime="$(_runtime "$profile")" || return 1
	[[ "$runtime" == v2 ]] && route=/api/info
	pwfile="$(_password_file "$profile")"
	[[ -s "$pwfile" ]] && pw="$(<"$pwfile")"
	printf 'user = "opencode:%s"\n' "$pw" |
		curl -fs -m 5 -K - "$(_server_url "$profile")${route}" |
		jq -er --arg runtime "$runtime" '
			select($runtime == "v2" or .healthy == true)
			| .version | ltrimstr("v") | select(startswith($runtime[1:] + ".")) | "v" + .
		' 2>/dev/null || true
	return 0
}

# ------------------------------------------------------------------ setup
cmd_setup() {
	local profile="${1:-}"
	[[ -n "$profile" ]] || _die "usage: chat-agent-helper.sh setup <profile>"
	_valid_profile "$profile"
	local file
	file="$(_config_file "$profile")"
	if [[ -f "$file" ]]; then
		print_info "config exists: ${file}"
		return 0
	fi
	mkdir -p "$CHAT_AGENT_CONFIG_DIR"
	local data
	data="$(_data_dir "$profile")"
	jq -n --arg profile "$profile" --arg data "$data" --arg home "$HOME" '{
		profile: $profile,
		platform: "nextcloud-talk",
		displayName: "Team AI",
		stateDir: $data,
		nextcloud: { url: "https://cloud.example.com", userEnv: "CHAT_AGENT_NC_USER", passwordEnv: "CHAT_AGENT_NC_APP_PASSWORD" },
		secrets: ["CHAT_AGENT_NC_USER", "CHAT_AGENT_NC_APP_PASSWORD"],
		opencode: {
			port: 4310,
			workdir: ($home + "/Git/your-agents-repo"),
			agent: "Build+",
			model: "anthropic/claude-opus-5-5"
		},
		systemPromptFile: "",
		allowGroups: [],
		users: {},
		pathMap: [],
		maxConcurrent: 6,
		reconcile: null,
		broker: null,
		sandbox: {
			enabled: true,
			protectRoots: [],
			allowPaths: [],
			denyWritePaths: [($home + "/.ssh"), ($home + "/.gnupg"), ($home + "/.config/aidevops"), ($home + "/.aidevops/agents"), ($home + "/Library/Keychains")],
			denyPaths: [],
			unsetEnv: ["SSH_AUTH_SOCK", "GH_TOKEN", "GITHUB_TOKEN"]
		}
	}' >"$file"
	chmod 600 "$file"
	print_success "wrote ${file}; edit it, store the secrets with 'aidevops secret set NAME', then run: chat-agent-helper.sh doctor ${profile}"
	return 0
}

# ------------------------------------------------------------------ sandbox
_sbpl_quote() {
	local value="$1"
	value="${value//\\/\\\\}"
	value="${value//\"/\\\"}"
	printf '"%s"' "$value"
	return 0
}

cmd_sandbox_profile() {
	local profile="$1"
	_require_config "$profile"
	local file
	file="$(_config_file "$profile")"
	printf '(version 1)\n(allow default)\n'
	printf ';; chat-agent %s: generated by chat-agent-helper.sh — do not edit\n' "$profile"
	local root path parent
	while IFS= read -r root; do
		[[ -n "$root" ]] || continue
		printf '(deny file-read* file-write* (subpath %s))\n' "$(_sbpl_quote "$root")"
		# Allow stat() on every ancestor so allowed descendants stay reachable by path.
		parent="$root"
		while [[ "$parent" != "/" && -n "$parent" ]]; do
			printf '(allow file-read-metadata (literal %s))\n' "$(_sbpl_quote "$parent")"
			parent="$(dirname "$parent")"
		done
	done < <(jq -r '.sandbox.protectRoots[]? // empty' "$file")
	while IFS= read -r path; do
		[[ -n "$path" ]] || continue
		parent="$(dirname "$path")"
		while [[ "$parent" != "/" && -n "$parent" ]]; do
			printf '(allow file-read-metadata (literal %s))\n' "$(_sbpl_quote "$parent")"
			parent="$(dirname "$parent")"
		done
		printf '(allow file-read* file-write* (subpath %s))\n' "$(_sbpl_quote "$path")"
	done < <(jq -r '.sandbox.allowPaths[]? // empty' "$file")
	# Keep V2 code and config read-only. Never reopen a protected tree:
	# data, state, cache and tmp follow the operator's allowPaths above.
	if [[ "$(_runtime "$profile")" == v2 ]]; then
		local root_v2="${AIDEVOPS_OPENCODE_V2_ROOT:-$HOME/.aidevops/runtimes/opencode-v2}"
		for path in config runtime bin; do
			printf '(deny file-write* (subpath %s))\n' "$(_sbpl_quote "$root_v2/$path")"
		done
		printf '(deny file-read* file-write* (subpath %s))\n' "$(_sbpl_quote "$HOME/.local/share/opencode")"
	fi
	while IFS= read -r path; do
		[[ -n "$path" ]] || continue
		printf '(deny file-write* (subpath %s))\n' "$(_sbpl_quote "$path")"
	done < <(jq -r '.sandbox.denyWritePaths[]? // empty' "$file")
	while IFS= read -r path; do
		[[ -n "$path" ]] || continue
		printf '(deny file-read* file-write* (subpath %s))\n' "$(_sbpl_quote "$path")"
	done < <(jq -r '.sandbox.denyPaths[]? // empty' "$file")
	_sandbox_credential_denies "$file"
	return 0
}

# _sandbox_credential_denies <config>: built-in rules, emitted last so no allowPaths entry can
# re-open them. Always: chat-agent configs and the broker's HMAC key and files root (served only
# through the broker). By default also every credential that acts outside the sandbox: SSH keys,
# GPG/gopass, the gh token (file and keychain), aidevops secret files. A profile whose sessions
# deliberately use `aidevops secret`, gh or ssh sets sandbox.allowCredentials: true.
_sandbox_credential_denies() {
	local file="$1"
	local path credentials=1
	jq -e '.sandbox.allowCredentials == true' "$file" >/dev/null && credentials=0
	printf ';; built-in denies (chat-agent-helper.sh _sandbox_credential_denies)\n'
	while IFS= read -r path; do
		[[ -n "$path" ]] || continue
		printf '(deny file-read* file-write* (subpath %s))\n' "$(_sbpl_quote "$path")"
	done < <(
		printf '%s\n' "$CHAT_AGENT_CONFIG_DIR"
		jq -r '.broker.keyFile // empty, .broker.files.localRoot // empty' "$file"
		[[ "$credentials" -eq 1 ]] && printf '%s\n' "${HOME}/.ssh" "${HOME}/.gnupg" "${HOME}/.password-store" \
			"${HOME}/.config/gh" "${HOME}/.config/gopass" "${HOME}/.local/share/gopass" \
			"${HOME}/.config/aidevops/credentials.sh" "${HOME}/.config/aidevops/mcp-env.sh" \
			"${HOME}/.config/aidevops/keys" "${HOME}/.config/aidevops/vault" "${HOME}/.config/aidevops/tenants" \
			"${HOME}/.config/aidevops/plist-env-overrides.json"
	)
	# With a broker, state.json carries the roles and access map it trusts: read-only to sessions.
	path="$(jq -r 'if .broker then .stateDir // empty else empty end' "$file")"
	[[ -n "$path" ]] && printf '(deny file-write* (subpath %s))\n' "$(_sbpl_quote "$path")"
	# The keychain is reached through securityd, not file reads: `security find-generic-password`
	# would otherwise return the gh token.
	if [[ "$credentials" -eq 1 ]]; then
		printf '(deny mach-lookup (global-name "com.apple.SecurityServer") (global-name "com.apple.securityd.xpc"))\n'
	fi
	return 0
}

# ------------------------------------------------------------------ launchd entry points
cmd_run_server() {
	local profile="$1"
	_require_config "$profile"
	local data port workdir pwfile
	data="$(_data_dir "$profile")"
	port="$(_cfg "$profile" '.opencode.port')"
	workdir="$(_cfg "$profile" '.opencode.workdir')"
	pwfile="$(_password_file "$profile")"
	[[ -n "$port" && -d "$workdir" ]] || _die "opencode.port and an existing opencode.workdir are required"
	mkdir -p "$data"
	if [[ -f "$SCRIPT_DIR/chat-agent-generation.mjs" ]]; then
		node "$SCRIPT_DIR/chat-agent-generation.mjs" --stamp-server "$$" "$(_config_file "$profile")" "$data" "$(_runtime "$profile")" ||
			print_warning "Unable to record server generation"
	fi
	if [[ ! -s "$pwfile" ]]; then
		(umask 077 && openssl rand -hex 24 >"$pwfile")
	fi
	OPENCODE_SERVER_PASSWORD="$(<"$pwfile")"
	export OPENCODE_SERVER_PASSWORD
	# A chat-driven service has no terminal: headless mode disables interactive-only plugin
	# behaviour (greeting, steering prompts) and enables the headless permission broker.
	export AIDEVOPS_HEADLESS=1
	export AIDEVOPS_CHAT_AGENT_PROFILE="$profile"
	# Headless command policy denies loopback HTTP by default; the broker is this profile's own
	# capability-checked endpoint (command_policy_localdev.py trusted_loopback_ports).
	local broker_port
	broker_port="$(_cfg "$profile" '.broker.port // empty')"
	if [[ "$broker_port" =~ ^[0-9]+$ ]]; then
		export AIDEVOPS_TRUSTED_LOOPBACK_PORTS="$broker_port"
	fi
	local key value
	while IFS=$'\t' read -r key value; do
		[[ "$key" =~ ^[A-Z_][A-Z0-9_]*$ ]] && export "${key}=${value}"
	done < <(jq -r '.opencode.env // {} | to_entries[] | [.key, (.value|tostring)] | @tsv' "$(_config_file "$profile")")
	# Credentials that reach outside the sandbox without a file read (ssh-agent socket, tokens).
	while IFS= read -r key; do
		[[ "$key" =~ ^[A-Z_][A-Z0-9_]*$ ]] && unset "$key"
	done < <(jq -r '.sandbox.unsetEnv[]? // empty' "$(_config_file "$profile")")
	local opencode_bin
	opencode_bin="$(_runtime_bin "$profile")" || _die "selected OpenCode runtime unavailable"
	cd "$workdir"
	if [[ "$(_cfg "$profile" '.sandbox.enabled')" == "true" ]]; then
		# After a reboot an external volume may mount after login. Starting without it would
		# leave the agent blind, so exit and let launchd retry (ThrottleInterval).
		local p
		while IFS= read -r p; do
			if [[ -n "$p" && ! -e "$p" ]]; then
				printf '%s waiting for %s (not mounted yet?)\n' "$(date -u +%FT%TZ)" "$p" >&2
				sleep 30
				return 1
			fi
		done < <(jq -r '.sandbox.allowPaths[]? // empty' "$(_config_file "$profile")")
		local sb="${data}/sandbox.sb"
		cmd_sandbox_profile "$profile" >"${sb}.tmp"
		mv "${sb}.tmp" "$sb"
		exec /usr/bin/sandbox-exec -f "$sb" "$opencode_bin" serve --hostname 127.0.0.1 --port "$port"
	fi
	exec "$opencode_bin" serve --hostname 127.0.0.1 --port "$port"
}

# _bridge_env <profile>: write runtime.json and export the profile's secrets into this shell.
_bridge_env() {
	local profile="$1"
	_require_config "$profile"
	local file data runtime
	file="$(_config_file "$profile")"
	data="$(_data_dir "$profile")"
	mkdir -p "$data"
	runtime="${data}/runtime.json"
	# Derived settings are written next to state so the user config stays declarative.
	local selected
	selected="$(_runtime "$profile")" || _die "invalid OpenCode runtime"
	jq --arg selected "$selected" --arg url "$(_server_url "$profile")" --arg pw "$(_password_file "$profile")" \
		--arg restart "gui/$(id -u)/$(_label "$profile" server)" \
		'.opencode.runtime = $selected | .opencode.url = $url | .opencode.passwordFile = $pw
		| .opencode.restartCommand = ["/bin/launchctl", "kickstart", "-k", $restart]' \
		"$file" >"${runtime}.tmp"
	chmod 600 "${runtime}.tmp"
	mv "${runtime}.tmp" "$runtime"
	local name value
	while IFS= read -r name; do
		[[ "$name" =~ ^[A-Z_][A-Z0-9_]*$ ]] || _die "invalid secret name in config: ${name}"
		value="$("${SCRIPT_DIR}/secret-helper.sh" get "$name" 2>/dev/null)" || _die "secret ${name} unavailable (aidevops secret set ${name})"
		[[ -n "$value" ]] || _die "secret ${name} is empty"
		export "${name}=${value}"
	done < <(jq -r '.secrets[]? // empty' "$file")
	return 0
}

cmd_run_bridge() {
	local profile="$1"
	_bridge_env "$profile"
	local -a args=(--config "$(_data_dir "$profile")/runtime.json")
	if [[ "$SCRIPT_DIR" == "$HOME/.aidevops/agents/scripts" ]]; then
		args+=(--managed-profile "$(_config_file "$profile")")
	fi
	exec node "${SCRIPT_DIR}/chat-agent-bridge.mjs" "${args[@]}"
}

# post <profile> <channel> <file|->: post as the agent account (handoffs, announcements).
# The channel's session receives it as context on its next turn; it never starts a turn.
cmd_post() {
	local profile="$1"
	local room="$2"
	local file="$3"
	[[ -n "$room" && -n "$file" ]] || _die "usage: chat-agent-helper.sh post <profile> <channel token|key|name> <file|->"
	[[ "$file" == "-" || -r "$file" ]] || _die "cannot read ${file}"
	_bridge_env "$profile"
	node "${SCRIPT_DIR}/chat-agent-post.mjs" --config "$(_data_dir "$profile")/runtime.json" --room "$room" --file "$file"
	return $?
}

# ------------------------------------------------------------------ launchd management
# _xml <text>: escape for a plist <string> (paths may contain &, < or >). sed, not ${s//&/…}:
# Bash 5.2 treats & in a pattern-substitution replacement as the matched text.
_xml() {
	local s="$1"
	printf '%s' "$s" | sed -e 's/&/\&amp;/g' -e 's/</\&lt;/g' -e 's/>/\&gt;/g'
	return 0
}

_write_plist() {
	local profile="$1"
	local role="$2"
	local label plist logdir path_value
	label="$(_label "$profile" "$role")"
	plist="${CHAT_AGENT_LAUNCH_DIR}/${label}.plist"
	logdir="$(_data_dir "$profile")/logs"
	mkdir -p "$logdir" "$CHAT_AGENT_LAUNCH_DIR"
	local dir binary runtime
	runtime="$(_runtime "$profile")" || _die "invalid OpenCode runtime"
	binary="$(_runtime_bin "$profile" "$runtime")" || _die "cannot install launchd job: selected OpenCode runtime unavailable"
	path_value=""
	for dir in "$HOME/.local/bin" "$(dirname "$binary")" "$(dirname "$(command -v node)")" \
		/opt/homebrew/bin /usr/local/bin /usr/bin /bin /usr/sbin /sbin; do
		case ":${path_value}:" in *":${dir}:"*) ;; *) path_value="${path_value:+${path_value}:}${dir}" ;; esac
	done
	local x_label x_script x_profile x_path x_home x_xdg x_log
	x_label="$(_xml "$label")"
	x_script="$(_xml "${SCRIPT_DIR}/chat-agent-helper.sh")"
	x_profile="$(_xml "$profile")"
	x_path="$(_xml "$path_value")"
	x_home="$(_xml "$HOME")"
	x_xdg="$(_xml "${XDG_CONFIG_HOME:-${HOME}/.config}")"
	x_log="$(_xml "${logdir}/${role}.log")"
	cat >"$plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>Label</key><string>${x_label}</string>
	<key>ProgramArguments</key>
	<array>
		<string>/bin/bash</string>
		<string>${x_script}</string>
		<string>run-${role}</string>
		<string>${x_profile}</string>
	</array>
	<key>EnvironmentVariables</key>
	<dict>
		<key>PATH</key><string>${x_path}</string>
		<key>HOME</key><string>${x_home}</string>
		<key>XDG_CONFIG_HOME</key><string>${x_xdg}</string>
		<key>AIDEVOPS_OPENCODE_PROFILE</key><string>${runtime}</string>
	</dict>
	<key>RunAtLoad</key><true/>
	<key>KeepAlive</key><true/>
	<key>ThrottleInterval</key><integer>30</integer>
	<key>ProcessType</key><string>Interactive</string>
	<key>StandardOutPath</key><string>${x_log}</string>
	<key>StandardErrorPath</key><string>${x_log}</string>
</dict>
</plist>
PLIST
	plutil -lint "$plist" >/dev/null || _die "generated plist failed validation: ${plist}"
	printf '%s\n' "$plist"
	return 0
}

# _bootout <label>: unload a job and wait until launchd has removed it. bootout returns
# before a running job has exited; bootstrapping the same label meanwhile fails with
# "Bootstrap failed: 5: Input/output error" and leaves the job unloaded.
_bootout() {
	local label="$1"
	local target
	target="gui/$(id -u)/${label}"
	launchctl bootout "$target" 2>/dev/null || true
	local i
	for ((i = 0; i < 40; i++)); do
		launchctl print "$target" >/dev/null 2>&1 || return 0
		sleep 0.5
	done
	print_warning "${label} still unloading after 20 s"
	return 0
}

# _bootstrap <plist> <label>: load a job; retry while a just-unloaded copy finishes exiting.
_bootstrap() {
	local plist="$1"
	local label="$2"
	local attempt
	for attempt in 1 2 3 4 5; do
		launchctl bootstrap "gui/$(id -u)" "$plist" 2>/dev/null && return 0
		sleep "$attempt"
	done
	launchctl bootstrap "gui/$(id -u)" "$plist" || _die "launchctl bootstrap failed for ${label}"
	return 0
}

cmd_install() {
	local profile="$1"
	_require_config "$profile"
	local role plist label
	for role in server bridge; do
		label="$(_label "$profile" "$role")"
		plist="$(_write_plist "$profile" "$role")"
		_bootout "$label"
		_bootstrap "$plist" "$label"
		print_success "installed ${label}"
	done
	return 0
}

cmd_uninstall() {
	local profile="$1"
	_valid_profile "$profile"
	local role label
	for role in bridge server; do
		label="$(_label "$profile" "$role")"
		_bootout "$label"
		rm -f "${CHAT_AGENT_LAUNCH_DIR}/${label}.plist"
		print_info "removed ${label}"
	done
	return 0
}

_roles_arg() {
	local which="${1:-}"
	case "$which" in
	"") printf 'server bridge\n' ;;
	server | bridge) printf '%s\n' "$which" ;;
	*) _die "role must be server or bridge" ;;
	esac
	return 0
}

cmd_start() {
	local profile="$1"
	local which="${2:-}"
	_valid_profile "$profile"
	local role
	for role in $(_roles_arg "$which"); do
		launchctl kickstart "gui/$(id -u)/$(_label "$profile" "$role")" || print_warning "${role} not installed (run install)"
	done
	return 0
}

cmd_stop() {
	local profile="$1"
	local which="${2:-}"
	_valid_profile "$profile"
	local role
	for role in $(_roles_arg "$which"); do
		# KeepAlive restarts a killed job; bootout is the durable stop.
		_bootout "$(_label "$profile" "$role")"
		print_info "stopped ${role} (start again with: chat-agent-helper.sh install ${profile})"
	done
	return 0
}

cmd_restart() {
	local profile="$1"
	local which="${2:-}"
	_valid_profile "$profile"
	local role
	for role in $(_roles_arg "$which"); do
		launchctl kickstart -k "gui/$(id -u)/$(_label "$profile" "$role")" || print_warning "${role} not installed (run install)"
	done
	return 0
}

_job_state() {
	local label="$1"
	local out
	out="$(launchctl print "gui/$(id -u)/${label}" 2>/dev/null)" || {
		printf 'not loaded\n'
		return 0
	}
	printf '%s\n' "$out" | awk -F'= ' '/^\tstate = /{s=$2} /^\tpid = /{p=$2} END{printf "%s%s\n", s, (p ? " pid " p : "")}'
	return 0
}

cmd_status() {
	local profile="${1:-}"
	local profiles=()
	if [[ -n "$profile" ]]; then
		profiles=("$profile")
	else
		local f
		for f in "$CHAT_AGENT_CONFIG_DIR"/*.json; do
			[[ -f "$f" ]] && profiles+=("$(basename "$f" .json)")
		done
	fi
	[[ ${#profiles[@]} -gt 0 ]] || {
		print_info "no chat-agent profiles configured"
		return 0
	}
	local p data hb age health bridge_job server_job
	for p in "${profiles[@]}"; do
		data="$(_data_dir "$p")"
		printf '%s\n' "== ${p}"
		server_job="$(_job_state "$(_label "$p" server)")"
		bridge_job="$(_job_state "$(_label "$p" bridge)")"
		printf '  server: %s\n' "$server_job"
		printf '  bridge: %s\n' "$bridge_job"
		health="$(_server_health "$p")"
		printf '  opencode: %s\n' "${health:-unreachable}"
		if [[ -f "$data/upgrade.json" ]]; then
			jq -r --arg bridge "${bridge_job##* }" --arg server "${server_job##* }" '
				if (.pid|tostring) != $bridge or (.serverPid and (.serverPid|tostring) != $server) then
					"  upgrade: stale process receipt"
				else "  upgrade: \(.status) (loaded \(.loaded), target \(.target // "unknown"))",
					"  adapter: \(.adapter // "unknown") \(.observed // "")"
				end' "$data/upgrade.json" || print_warning "Invalid upgrade receipt"
		else
			printf '  upgrade: untracked (waiting for managed bridge startup)\n'
		fi
		hb="${data}/heartbeat"
		if [[ -f "$hb" ]]; then
			age=$((($(date +%s) * 1000 - $(<"$hb")) / 1000))
			printf '  bridge heartbeat: %ss ago\n' "$age"
		fi
		if [[ -f "${data}/state.json" ]]; then
			jq -r '"  channels: \(.rooms|length) (sessions: \([.rooms[]|select(.sessionId)]|length)), managed: \(.managed|length)",
				"  in-flight: \(.turns|length)" ,
				(.turns[]? | "    \(.id) room \(.token[0:6]) since \((.startedAt/1000)|todate) resumes \(.resumes)"),
				"  queued: \([.queue[]?|length]|add // 0)"' "${data}/state.json"
		fi
	done
	return 0
}

cmd_rooms() {
	local profile="$1"
	_require_config "$profile"
	local st
	st="$(_data_dir "$profile")/state.json"
	[[ -f "$st" ]] || _die "no state yet: ${st}"
	jq -r '.rooms | to_entries | sort_by(.value.name) | .[] |
		"\(.value.name)\t\(.key)\t\(.value.sessionId // "-")\tthrough #\(.value.deliveredId)"' "$st" | column -t -s $'\t'
	return 0
}

cmd_attach() {
	local profile="$1"
	local match="${2:-}"
	_require_config "$profile"
	[[ -n "$match" ]] || _die "usage: chat-agent-helper.sh attach <profile> <room name text>"
	local st sid
	st="$(_data_dir "$profile")/state.json"
	sid="$(jq -r --arg m "$match" '[.rooms[] | select((.name|ascii_downcase|contains($m|ascii_downcase)) and .sessionId)][0].sessionId // empty' "$st")"
	[[ -n "$sid" ]] || _die "no channel with a session matches '${match}'"
	local binary
	binary="$(_runtime_bin "$profile")" || _die "selected OpenCode runtime unavailable"
	if [[ "$(_runtime "$profile")" == v2 ]]; then
		# shellcheck disable=SC2016 # printed for the operator
		printf 'OPENCODE_SERVER_PASSWORD="$(cat %q)" %q --server %q --session %q\n' \
			"$(_password_file "$profile")" "$binary" "$(_server_url "$profile")" "$sid"
	else
		# shellcheck disable=SC2016 # printed for the operator
		printf '%q attach %q --session %q --password "$(cat %q)"\n' \
			"$binary" "$(_server_url "$profile")" "$sid" "$(_password_file "$profile")"
	fi
	print_info "attaching joins the live session; avoid prompting it while a chat turn is running"
	return 0
}

cmd_reconcile() {
	local profile="$1"
	_valid_profile "$profile"
	local pid
	pid="$(launchctl print "gui/$(id -u)/$(_label "$profile" bridge)" 2>/dev/null | awk -F'= ' '/^\tpid = /{print $2}')"
	[[ -n "$pid" ]] || _die "bridge is not running"
	kill -USR1 "$pid"
	print_success "reconcile requested (see: chat-agent-helper.sh logs ${profile} bridge)"
	return 0
}

cmd_logs() {
	local profile="$1"
	local role="${2:-bridge}"
	local lines="${3:-60}"
	_valid_profile "$profile"
	tail -n "$lines" "$(_data_dir "$profile")/logs/${role}.log"
	return 0
}

# ------------------------------------------------------------------ doctor
_check() {
	local ok="$1"
	local msg="$2"
	if [[ "$ok" == "0" ]]; then
		print_success "$msg"
		return 0
	fi
	print_error "$msg"
	return 1
}

cmd_doctor() {
	local profile="$1"
	_require_config "$profile"
	local file fails=0 rc node_major
	file="$(_config_file "$profile")"
	node_major="$(node -p 'process.versions.node.split(".")[0]' 2>/dev/null || echo 0)"
	[[ "$node_major" -ge 22 ]] && rc=0 || rc=1
	_check "$rc" "node ${node_major} (>= 22 for global WebSocket)" || fails=$((fails + 1))
	_runtime_bin "$profile" >/dev/null && rc=0 || rc=1
	_check "$rc" "opencode $(_runtime "$profile") on PATH" || fails=$((fails + 1))
	[[ -d "$(_cfg "$profile" '.opencode.workdir')" ]] && rc=0 || rc=1
	_check "$rc" "workdir exists" || fails=$((fails + 1))
	local prompt_file
	prompt_file="$(_cfg "$profile" '.systemPromptFile')"
	if [[ -n "$prompt_file" ]]; then
		[[ -f "$prompt_file" ]] && rc=0 || rc=1
		_check "$rc" "system prompt file ${prompt_file}" || fails=$((fails + 1))
	fi
	local name
	while IFS= read -r name; do
		"${SCRIPT_DIR}/secret-helper.sh" check "$name" >/dev/null 2>&1 && rc=0 || rc=1
		_check "$rc" "secret ${name} resolvable" || fails=$((fails + 1))
	done < <(jq -r '.secrets[]? // empty' "$file")
	local user_env pw_env url code
	user_env="$(_cfg "$profile" '.nextcloud.userEnv')"
	pw_env="$(_cfg "$profile" '.nextcloud.passwordEnv')"
	url="$(_cfg "$profile" '.nextcloud.url')"
	# shellcheck disable=SC2016 # the inner bash -c script expands its own positional args
	code="$("${SCRIPT_DIR}/secret-helper.sh" "$user_env" "$pw_env" -- bash -c \
		'printf "user = \"%s:%s\"\n" "${!1}" "${!2}" | curl -s -o /dev/null -w "%{http_code}" -m 15 -K - -H "OCS-APIRequest: true" "$3/ocs/v2.php/cloud/user?format=json"' \
		_ "$user_env" "$pw_env" "$url" 2>/dev/null || true)"
	[[ "$code" == "200" ]] && rc=0 || rc=1
	_check "$rc" "Nextcloud login as the agent user (HTTP ${code:-none})" || fails=$((fails + 1))
	local push
	# notify_push is only advertised to authenticated users.
	# shellcheck disable=SC2016 # the inner bash -c script expands its own positional args
	push="$("${SCRIPT_DIR}/secret-helper.sh" "$user_env" "$pw_env" -- bash -c \
		'printf "user = \"%s:%s\"\n" "${!1}" "${!2}" | curl -s -m 15 -K - -H "OCS-APIRequest: true" "$3/ocs/v2.php/cloud/capabilities?format=json"' \
		_ "$user_env" "$pw_env" "$url" 2>/dev/null | jq -r '.ocs.data.capabilities.notify_push.endpoints.websocket // empty' 2>/dev/null || true)"
	if [[ -n "$push" ]]; then
		print_success "notify_push websocket advertised (instant mentions)"
	else
		print_warning "notify_push not advertised: mentions arrive by polling only"
	fi
	if [[ "$(_cfg "$profile" '.sandbox.enabled')" == "true" ]]; then
		local sb
		sb="$(mktemp)"
		cmd_sandbox_profile "$profile" >"$sb"
		/usr/bin/sandbox-exec -f "$sb" /usr/bin/true && rc=0 || rc=1
		rm -f "$sb"
		_check "$rc" "sandbox profile compiles" || fails=$((fails + 1))
		local path
		while IFS= read -r path; do
			[[ -e "$path" ]] && rc=0 || rc=1
			_check "$rc" "allowed path exists: ${path}" || fails=$((fails + 1))
		done < <(jq -r '.sandbox.allowPaths[]? // empty' "$file")
	fi
	if [[ "$(_cfg "$profile" '.broker // empty')" != "" ]]; then
		local broker_root broker_repo
		[[ "$(_cfg "$profile" '.broker.port')" =~ ^[0-9]+$ ]] && rc=0 || rc=1
		_check "$rc" "broker.port set" || fails=$((fails + 1))
		broker_root="$(_cfg "$profile" '.broker.files.localRoot // empty')"
		if [[ -n "$broker_root" ]]; then
			[[ -d "$broker_root" ]] && rc=0 || rc=1
			_check "$rc" "broker files root exists: ${broker_root}" || fails=$((fails + 1))
			[[ -n "$(_cfg "$profile" '.reconcile.command // empty')" ]] && rc=0 || rc=1
			_check "$rc" "reconcile.command set (it supplies the broker's access map)" || fails=$((fails + 1))
		fi
		broker_repo="$(_cfg "$profile" '.broker.issues.repo // empty')"
		if [[ -n "$broker_repo" ]]; then
			gh repo view "$broker_repo" --json name >/dev/null 2>&1 && rc=0 || rc=1
			_check "$rc" "broker issues repo readable with gh: ${broker_repo}" || fails=$((fails + 1))
		fi
		local data_argv=() data_arg
		while IFS= read -r data_arg; do
			data_argv+=("$data_arg")
		done < <(jq -r '.broker.data.command[]? // empty' "$file")
		if [[ ${#data_argv[@]} -gt 0 ]]; then
			[[ -x "${data_argv[0]}" ]] && rc=0 || rc=1
			_check "$rc" "broker data adapter executable: ${data_argv[0]}" || fails=$((fails + 1))
			# describe is static (no secrets, no network): it must list at least one query.
			"${data_argv[@]}" describe 2>/dev/null | jq -e '.queries | length > 0' >/dev/null 2>&1 && rc=0 || rc=1
			_check "$rc" "broker data adapter describes its queries" || fails=$((fails + 1))
		fi
	fi
	local health
	health="$(_server_health "$profile")"
	if [[ -n "$health" ]]; then
		print_success "opencode server responding: ${health}"
	else
		print_warning "opencode server not responding (not installed yet, or starting)"
	fi
	[[ "$fails" -eq 0 ]] || {
		print_error "${fails} check(s) failed"
		return 1
	}
	print_success "doctor passed"
	return 0
}

# UNION (not UNION ALL) also terminates on cyclic parent links.
_migration_children() {
	local db="$1"
	shift
	python3 - "$db" "$@" <<'PY' || return 1
import sqlite3
import sys
from pathlib import Path

roots = set(sys.argv[2:])
uri = Path(sys.argv[1]).resolve().as_uri() + "?mode=ro"
db = sqlite3.connect(uri, uri=True)
db.execute("PRAGMA query_only = 1")
if db.execute("SELECT 1 FROM sqlite_master WHERE type='table' AND name='session'").fetchone():
    descendants = set()
    for root in roots:
        rows = db.execute("""
            WITH RECURSIVE tree(id) AS (
                SELECT ?
                UNION
                SELECT s.id FROM session s JOIN tree t ON s.parent_id = t.id
            )
            SELECT id FROM tree
        """, (root,))
        descendants.update(row[0] for row in rows)
    for sid in sorted(descendants - roots):
        print(sid)
PY
	return 0
}

cmd_migrate_sessions() {
	local profile="${1:-}" children=1 source_db=''
	local -a args=(migrate-history)
	_require_config "$profile"
	shift
	while (($#)); do
		local option="$1" value="${2:-}"
		case "$option" in
		--dry-run) args+=(--dry-run) ;;
		--no-children) children=0 ;;
		--include-children) children=1 ;;
		--source)
			[[ -z "$source_db" ]] || _die "specify only one --source"
			[[ -f "$value" && -r "$value" ]] || _die "--source requires a readable V1 database"
			source_db="$value"
			args+=(--source "$source_db")
			shift
			;;
		*) _die "unknown migrate-sessions option: $option" ;;
		esac
		shift
	done
	_migrate_selected "$profile" "$children" "$source_db" "${args[@]}"
	return 0
}

_migrate_selected() {
	local profile="$1" children="$2" source_db="${3:-${XDG_DATA_HOME:-$HOME/.local/share}/opencode/opencode.db}"
	shift 3
	local state roots='' extra sid
	local -a args=("$@")
	state="$(_data_dir "$profile")/state.json"
	if [[ -f "$state" ]]; then
		roots=$(jq -r '.rooms // {} | .[] | .sessionId // empty | select(length > 0)' "$state" | sort -u)
	fi
	# Never run an unfiltered history import.
	if [[ -z "$roots" ]]; then
		printf '%s: no active channel sessions to migrate\n' "$profile"
		return 0
	fi
	local -a ids=()
	while IFS= read -r sid; do
		ids+=("$sid")
	done <<<"$roots"
	local root_count="${#ids[@]}"
	if [[ "$children" == 1 && -f "$source_db" && -r "$source_db" ]]; then
		extra=$(_migration_children "$source_db" "${ids[@]}")
		while IFS= read -r sid; do
			[[ -z "$sid" ]] || ids+=("$sid")
		done <<<"$extra"
	fi
	for sid in "${ids[@]}"; do
		[[ "$sid" =~ ^ses_[[:alnum:]_-]+$ ]] || _die "invalid session ID in migration selection"
		args+=(--session "$sid")
	done
	printf '%s: %d channel sessions, %d child sessions\n' "$profile" "$root_count" "$((${#ids[@]} - root_count))"
	exec bash "${CHAT_AGENT_RUNTIME_SWITCH_HELPER:-${SCRIPT_DIR}/opencode-runtime-switch-helper.sh}" "${args[@]}"
	return 0
}

usage() {
	sed -n '4,25p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'
	return 0
}

main() {
	local cmd="${1:-help}"
	shift || true
	case "$cmd" in
	setup) cmd_setup "$@" ;;
	install) cmd_install "${1:?profile}" ;;
	uninstall) cmd_uninstall "${1:?profile}" ;;
	start) cmd_start "${1:?profile}" "${2:-}" ;;
	stop) cmd_stop "${1:?profile}" "${2:-}" ;;
	restart) cmd_restart "${1:?profile}" "${2:-}" ;;
	status) cmd_status "${1:-}" ;;
	rooms) cmd_rooms "${1:?profile}" ;;
	migrate-sessions) cmd_migrate_sessions "$@" ;;
	attach) cmd_attach "${1:?profile}" "${2:-}" ;;
	reconcile) cmd_reconcile "${1:?profile}" ;;
	post) cmd_post "${1:?profile}" "${2:-}" "${3:-}" ;;
	logs) cmd_logs "${1:?profile}" "${2:-bridge}" "${3:-60}" ;;
	doctor) cmd_doctor "${1:?profile}" ;;
	sandbox-profile) cmd_sandbox_profile "${1:?profile}" ;;
	run-server) cmd_run_server "${1:?profile}" ;;
	run-bridge) cmd_run_bridge "${1:?profile}" ;;
	help | -h | --help) usage ;;
	*)
		print_error "unknown command: ${cmd}"
		usage
		return 1
		;;
	esac
	return 0
}

main "$@"
