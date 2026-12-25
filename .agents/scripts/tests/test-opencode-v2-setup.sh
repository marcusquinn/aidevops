#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/../../.." && pwd)"
SANDBOX="$(mktemp -d -t aidevops-opencode-v2-setup.XXXXXX)"
trap 'rm -rf "$SANDBOX"' EXIT
export HOME="$SANDBOX/home"
mkdir -p "$HOME"
# Run from an opencode2 shell, the shim's exports point at the live V2 runtime.
# HOME alone does not isolate them; leaking them let this test overwrite the
# live V2 config and break V2 provider auth (GH#32738).
unset OPENCODE_CONFIG OPENCODE_CONFIG_DIR XDG_CONFIG_HOME XDG_DATA_HOME XDG_CACHE_HOME XDG_STATE_HOME \
	AIDEVOPS_OPENCODE_PROFILE AIDEVOPS_OPENCODE_V2_ROOT AIDEVOPS_OPENCODE_V2_CONFIG_HOME \
	AIDEVOPS_OPENCODE_V2_CONFIG_DIR AIDEVOPS_OPENCODE_V2_CONFIG AIDEVOPS_OPENCODE_V2_STATE_HOME \
	AIDEVOPS_OAUTH_POOL_FILE AIDEVOPS_SKIP_OPENCODE_V2_SERVICE_RESTART AIDEVOPS_OPENCODE_V2_PORT

print_info() { :; }
print_success() { :; }
print_warning() { :; }
print_skip() { :; }
setup_track_skipped() { :; }
setup_track_deferred() { :; }
setup_track_configured() { :; }

# shellcheck source=/dev/null
source "$REPO_ROOT/.agents/scripts/setup/modules/mcp-setup.sh"

config="$SANDBOX/opencode.json"
jq -n --arg old "file://$HOME/.aidevops/agents/plugins/opencode-aidevops/index.mjs" \
	'{plugin:["file:///custom/plugin.mjs", "file:///old/plugins/opencode-aidevops/custom.mjs", $old]}' >"$config"
# setup.sh's print_* helpers write to stdout; the captured status must stay clean.
print_success() { printf '[SUCCESS] %s\n' "$1"; }
registered_status=$(_setup_opencode_plugins_register_file_url "$config" \
	"$HOME/.aidevops/agents/plugins/opencode-aidevops/v2-plugin" plugins 2>/dev/null)
print_success() { :; }
[[ "$registered_status" == "true" ]]
jq -e '
  (has("plugin") | not)
  and ((.plugins | index("file:///custom/plugin.mjs")) != null)
  and ((.plugins | index("file:///old/plugins/opencode-aidevops/custom.mjs")) != null)
  and ([.plugins[] | select(endswith("/v2-plugin"))] | length == 1)
' "$config" >/dev/null

# Exercise the active setup module rather than the legacy compatibility copy.
# shellcheck source=/dev/null
source "$REPO_ROOT/.agents/scripts/setup/modules/tool-install.sh"
mkdir -p "$SANDBOX/bin"
cat >"$SANDBOX/bin/opencode2" <<'SHIM'
#!/usr/bin/env bash
[[ "${1:-}" == "--version" ]] && printf 'opencode v2.0.3\n'
[[ "${1:-}" == "--help" ]] && printf 'OpenCode command line interface\nrun  Run OpenCode with a message\n'
exit 0
SHIM
chmod +x "$SANDBOX/bin/opencode2"
AIDEVOPS_OPENCODE_PROFILE=v2 _setup_validate_opencode_binary "$SANDBOX/bin/opencode2"
if AIDEVOPS_OPENCODE_PROFILE=v1 _setup_validate_opencode_binary "$SANDBOX/bin/opencode2"; then
	printf 'V1 validator accepted a V2 binary\n' >&2
	exit 1
fi
PATH="$SANDBOX/bin:$PATH" AIDEVOPS_OPENCODE_PROFILE=v2 \
	OPENCODE_BIN="$SANDBOX/bin/opencode2" setup_opencode_cli
[[ "$(<"$HOME/.aidevops/.opencode-bin-resolved")" == "$HOME/.local/bin/opencode2" ]]
[[ "$(<"$HOME/.aidevops/.opencode-v2-bin-resolved")" == "$HOME/.local/bin/opencode2" ]]
[[ -x "$HOME/.local/bin/opencode2" ]]
[[ ! -e "$HOME/.local/bin/opencode" ]]
grep -Fq '# aidevops:opencode-v2-isolation' "$HOME/.local/bin/opencode2"
grep -Fxq "$(_setup_opencode_v2_shim_version_marker)" "$HOME/.local/bin/opencode2"
grep -Eq '^exec ".*/opencode2" "\$@"$' "$HOME/.local/bin/opencode2"
resolved_v2_binary=$(PATH="/usr/bin:/bin" _setup_opencode_plugins_resolve_binary opencode2 v2)
[[ "$resolved_v2_binary" == "$HOME/.local/bin/opencode2" ]]

cat >"$SANDBOX/bin/opencode" <<'SHIM'
#!/usr/bin/env bash
[[ "${1:-}" == "--version" ]] && printf '1.18.29\n'
[[ "${1:-}" == "--help" ]] && printf 'opencode run [message]\n'
exit 0
SHIM
chmod +x "$SANDBOX/bin/opencode"
PATH="$SANDBOX/bin:$PATH" AIDEVOPS_OPENCODE_PROFILE=v1 \
	OPENCODE_BIN="$SANDBOX/bin/opencode" setup_opencode_runtimes
[[ "$(<"$HOME/.aidevops/.opencode-bin-resolved")" == "$HOME/.local/bin/opencode" ]]
[[ "$(<"$HOME/.aidevops/.opencode-v1-bin-resolved")" == "$HOME/.local/bin/opencode" ]]
[[ "$(<"$HOME/.aidevops/.opencode-v2-bin-resolved")" == "$HOME/.local/bin/opencode2" ]]
[[ -x "$HOME/.local/bin/opencode" && -x "$HOME/.local/bin/opencode2" ]]

# GH#38922: with no profile override, a global OpenCode 2 (`opencode v2.3.0`)
# is validated and recorded as the primary runtime, never healed to V1.
(
	cat >"$SANDBOX/bin/opencode" <<'SHIM'
#!/usr/bin/env bash
[[ "${1:-}" == "--version" ]] && printf 'opencode v2.3.0\n'
[[ "${1:-}" == "--help" ]] && printf 'OpenCode command line interface\nrun  Run OpenCode with a message\n'
exit 0
SHIM
	npm_global_install() { touch "$SANDBOX/unexpected-v1-heal"; return 1; }
	PATH="$SANDBOX/bin:$PATH" AIDEVOPS_INSTALL_OPENCODE2_PREVIEW=0 setup_opencode_runtimes
	[[ ! -e "$SANDBOX/unexpected-v1-heal" ]]
	[[ "$("$SANDBOX/bin/opencode" --version)" == "opencode v2.3.0" ]]
	[[ "$(<"$HOME/.aidevops/.opencode-bin-resolved")" == "$HOME/.local/bin/opencode" ]]
	[[ "$("$HOME/.local/bin/opencode" --version)" == "opencode v2.3.0" ]]
	if grep -Fq '# aidevops:opencode-v2-isolation' "$HOME/.local/bin/opencode"; then
		printf 'global OpenCode 2 received the isolated V2 shim\n' >&2
		exit 1
	fi
	# The isolated opencode2 shim exports the V2 profile with a private
	# OPENCODE_CONFIG; that is not an explicit choice, so setup run from such a
	# session still detects the global OpenCode 2 and skips the V1 rollback.
	PATH="$SANDBOX/bin:$PATH" AIDEVOPS_INSTALL_OPENCODE2_PREVIEW=0 AIDEVOPS_OPENCODE_PROFILE=v2 \
		OPENCODE_CONFIG="$SANDBOX/isolated-opencode.json" setup_opencode_runtimes
	[[ ! -e "$SANDBOX/unexpected-v1-heal" ]]
	[[ "$("$HOME/.local/bin/opencode" --version)" == "opencode v2.3.0" ]]
	# A non-canonical spelling of the shared config that does not exist yet is
	# still the shared config, so an explicit V1 stays explicit (realpath parity
	# with shared_config_profile()).
	[[ ! -e "$HOME/.config/opencode/opencode.json" ]] || mv "$HOME/.config/opencode/opencode.json" "$SANDBOX/shared-config.bak"
	AIDEVOPS_OPENCODE_PROFILE=v1 OPENCODE_CONFIG="$HOME/.config/opencode/./opencode.json" \
		_setup_opencode_profile_override_is_explicit
	if AIDEVOPS_OPENCODE_PROFILE=v1 OPENCODE_CONFIG="$SANDBOX/isolated-opencode.json" \
		_setup_opencode_profile_override_is_explicit; then
		printf 'isolated OPENCODE_CONFIG was treated as an explicit shared profile\n' >&2
		exit 1
	fi
	[[ ! -e "$SANDBOX/shared-config.bak" ]] || mv "$SANDBOX/shared-config.bak" "$HOME/.config/opencode/opencode.json"
	cat >"$SANDBOX/bin/opencode" <<'SHIM'
#!/usr/bin/env bash
[[ "${1:-}" == "--version" ]] && printf '1.18.29\n'
[[ "${1:-}" == "--help" ]] && printf 'opencode run [message]\n'
exit 0
SHIM
)

# GH#41007: the update check's background setup scrub must drop the opencode2
# shim's profile together with its foreign OPENCODE_CONFIG, so the shared
# config falls back to the installed global major (V1 stub above).
eval "$(sed -n '/^_scrub_inherited_opencode_session_env() {/,/^}/p' \
	"$REPO_ROOT/.agents/scripts/aidevops-update-check.sh")"
scrubbed_profile=$(
	export AIDEVOPS_OPENCODE_PROFILE=v2 OPENCODE_CONFIG="$SANDBOX/isolated-opencode.json" \
		OPENCODE_CONFIG_DIR="$SANDBOX"
	_scrub_inherited_opencode_session_env
	[[ -z "${OPENCODE_CONFIG:-}${OPENCODE_CONFIG_DIR:-}" ]] || exit 1
	PATH="$SANDBOX/bin:$PATH" python3 "$REPO_ROOT/.agents/scripts/opencode-runtime-profile.py" shared 2>/dev/null
)
[[ "$scrubbed_profile" == "v1" ]] ||
	{ printf 'update-check scrub kept the isolated opencode2 profile: %s\n' "$scrubbed_profile" >&2; exit 1; }
explicit_profile=$(
	export AIDEVOPS_OPENCODE_PROFILE=v2
	_scrub_inherited_opencode_session_env
	printf '%s' "${AIDEVOPS_OPENCODE_PROFILE:-}"
)
[[ "$explicit_profile" == "v2" ]] ||
	{ printf 'update-check scrub dropped an explicit profile\n' >&2; exit 1; }
# GH#42542: V2-owned XDG dirs and V2 runtime node_modules/.bin PATH entries
# must also be scrubbed, while unrelated user XDG paths survive.
v2_scrub_result=$(
	export AIDEVOPS_OPENCODE_PROFILE=v2
	export XDG_CONFIG_HOME="$HOME/.aidevops/runtimes/opencode-v2/config"
	export XDG_DATA_HOME="$SANDBOX/user-xdg-data"
	export XDG_CACHE_HOME="$HOME/.aidevops/runtimes/opencode-v2/cache"
	export XDG_STATE_HOME="$HOME/.aidevops/runtimes/opencode-v2/state"
	export PATH="$HOME/.aidevops/runtimes/opencode-v2/runtime/node_modules/.bin:$SANDBOX/bin:/usr/bin:/bin"
	_scrub_inherited_opencode_session_env
	printf '%s|%s|%s|%s|%s|%s' \
		"${AIDEVOPS_OPENCODE_PROFILE:-}" "${XDG_CONFIG_HOME:-}" "${XDG_DATA_HOME:-}" \
		"${XDG_CACHE_HOME:-}" "${XDG_STATE_HOME:-}" "$PATH"
)
[[ "$v2_scrub_result" == "||$SANDBOX/user-xdg-data|||$SANDBOX/bin:/usr/bin:/bin" ]] ||
	{ printf 'update-check scrub did not strip V2 XDG/PATH state: %s\n' "$v2_scrub_result" >&2; exit 1; }
isolated_pool="$SANDBOX/isolated-oauth-pool.json"
resolved_pool=$(AIDEVOPS_OAUTH_POOL_FILE="$isolated_pool" node --input-type=module -e \
	'import(process.argv[1]).then((module) => process.stdout.write(module.POOL_FILE))' \
	"$REPO_ROOT/.agents/plugins/opencode-aidevops/oauth-pool-constants.mjs")
[[ "$resolved_pool" == "$isolated_pool" ]]
grep -Fq "POOL_FILE=\"\${AIDEVOPS_OAUTH_POOL_FILE:-" "$REPO_ROOT/.agents/scripts/oauth-pool-helper.sh"

mkdir -p "$HOME/.aidevops/agents/plugins/opencode-aidevops/v2-plugin"
printf 'export default {};\n' >"$HOME/.aidevops/agents/plugins/opencode-aidevops/v2-plugin/index.mjs"
framework_guide="$HOME/.aidevops/agents/AGENTS.md"
printf '# AI DevOps Framework - User Guide\n' >"$framework_guide"
find_opencode_config() { printf '%s\n' "${OPENCODE_CONFIG:-$config}"; }
# Pre-seed the legacy auto-discovered symlink that caused OpenCode V2 to reject
# the config entry with "Duplicate plugin ID: aidevops"; setup must remove it.
v2_plugins_dir="$HOME/.aidevops/runtimes/opencode-v2/config/opencode/plugins"
v2_symlink="$v2_plugins_dir/aidevops-v2"
mkdir -p "$v2_plugins_dir"
ln -s "$HOME/.aidevops/agents/plugins/opencode-aidevops/v2-plugin" "$v2_symlink"
ln -s "$SANDBOX/user-owned-plugin" "$v2_plugins_dir/user-owned"
PATH="$SANDBOX/bin:$PATH" AIDEVOPS_OPENCODE_PROFILE=v2 setup_opencode_plugins
v2_config="$HOME/.aidevops/runtimes/opencode-v2/config/opencode/opencode.json"
jq -e '
  (has("plugin") | not)
  and .compaction.buffer == 32000
  and ([.plugins[] | select(endswith("/v2-plugin"))] | length == 1)
' "$v2_config" >/dev/null
[[ ! -e "$v2_symlink" && ! -L "$v2_symlink" ]]
# GH#42959: fresh isolated V2 setup seeds a non-ephemeral managed service port.
v2_service_json="$HOME/.aidevops/runtimes/opencode-v2/config/opencode/service.json"
jq -e '. == {"port":4097}' "$v2_service_json" >/dev/null
[[ "$(python3 -c 'import os,stat,sys; print(format(stat.S_IMODE(os.stat(sys.argv[1]).st_mode), "o"))' "$v2_service_json")" == "600" ]] ||
	{ printf 'seeded service.json is not mode 0600\n' >&2; exit 1; }
[[ -L "$v2_plugins_dir/user-owned" ]]
jq -e '(.plugins | index("file:///custom/plugin.mjs")) != null' "$config" >/dev/null
# V2 loads <config>/opencode/AGENTS.md; setup syncs a stable non-symlink copy
# of the framework guide there (GH#32498, GH#42862) so bundle swaps with
# identical content keep a stable realpath/inode and do not re-inject it.
v2_guide="$HOME/.aidevops/runtimes/opencode-v2/config/opencode/AGENTS.md"
[[ -f "$v2_guide" && ! -L "$v2_guide" ]] && cmp -s "$framework_guide" "$v2_guide" ||
	{ printf 'V2 config did not sync a stable regular-file copy of framework AGENTS.md\n' >&2; exit 1; }
v2_guide_ino_before=$(python3 -c 'import os, sys; print(os.stat(sys.argv[1]).st_ino)' "$v2_guide")
PATH="$SANDBOX/bin:$PATH" AIDEVOPS_OPENCODE_PROFILE=v2 setup_opencode_plugins
v2_guide_ino_after=$(python3 -c 'import os, sys; print(os.stat(sys.argv[1]).st_ino)' "$v2_guide")
[[ "$v2_guide_ino_before" == "$v2_guide_ino_after" ]] ||
	{ printf 'identical V2 AGENTS.md was rewritten unnecessarily across setup\n' >&2; exit 1; }
# Changing framework AGENTS.md updates the unmodified managed copy once.
printf '# framework guide v2\n' >"$framework_guide"
PATH="$SANDBOX/bin:$PATH" AIDEVOPS_OPENCODE_PROFILE=v2 setup_opencode_plugins
cmp -s "$framework_guide" "$v2_guide" ||
	{ printf 'managed V2 AGENTS.md did not update when framework guide changed\n' >&2; exit 1; }
# Editing the managed file turns it into user-owned content that survives updates.
printf '# user edited guide\n' >"$v2_guide"
printf '# framework guide v3\n' >"$framework_guide"
PATH="$SANDBOX/bin:$PATH" AIDEVOPS_OPENCODE_PROFILE=v2 setup_opencode_plugins
[[ "$(<"$v2_guide")" == "# user edited guide" ]] ||
	{ printf 'user-edited V2 AGENTS.md was overwritten\n' >&2; exit 1; }
# Legacy managed symlinks under ~/.aidevops/ migrate to the stable regular file.
ln -sfn "$HOME/.aidevops/agents/stale-guide.md" "$v2_guide"
PATH="$SANDBOX/bin:$PATH" AIDEVOPS_OPENCODE_PROFILE=v2 setup_opencode_plugins
[[ -f "$v2_guide" && ! -L "$v2_guide" ]] && cmp -s "$framework_guide" "$v2_guide" ||
	{ printf 'stale managed V2 AGENTS.md link was not migrated to regular file\n' >&2; exit 1; }
custom_v2_root="$SANDBOX/custom-v2-root"
mkdir -p "$custom_v2_root/config/opencode"
printf 'user guide\n' >"$custom_v2_root/config/opencode/AGENTS.md"
printf '{"compaction":{"buffer":18000,"auto":false}}\n' >"$custom_v2_root/config/opencode/opencode.json"
PATH="$SANDBOX/bin:$PATH" AIDEVOPS_OPENCODE_PROFILE=v2 \
	AIDEVOPS_OPENCODE_V2_ROOT="$custom_v2_root" setup_opencode_plugins
jq -e '.compaction == {"buffer":18000,"auto":false}' "$custom_v2_root/config/opencode/opencode.json" >/dev/null
[[ ! -L "$custom_v2_root/config/opencode/AGENTS.md" ]]
[[ "$(<"$custom_v2_root/config/opencode/AGENTS.md")" == "user guide" ]] ||
	{ printf 'user-authored V2 AGENTS.md was replaced\n' >&2; exit 1; }
[[ ! -L "$custom_v2_root/config/opencode/plugins/aidevops-v2" ]]
# GH#42959: port seeding merges, preserves, and fails closed.
svc_dir="$custom_v2_root/config/opencode"
run_v2_setup() { (export PATH="$SANDBOX/bin:$PATH" AIDEVOPS_OPENCODE_PROFILE=v2 AIDEVOPS_OPENCODE_V2_ROOT="$custom_v2_root"; [[ $# -eq 0 ]] || export "${1%%=*}=${1#*=}"; setup_opencode_plugins); return 0; }
printf '{"password":"keep-me"}\n' >"$svc_dir/service.json"
run_v2_setup
jq -e '. == {"password":"keep-me","port":4097}' "$svc_dir/service.json" >/dev/null
printf '{"port":4555,"password":"keep-me"}\n' >"$svc_dir/service.json"
run_v2_setup
jq -e '. == {"port":4555,"password":"keep-me"}' "$svc_dir/service.json" >/dev/null
printf 'not json\n' >"$svc_dir/service.json"
run_v2_setup
[[ "$(<"$svc_dir/service.json")" == "not json" ]] || { printf 'invalid service.json was modified\n' >&2; exit 1; }
printf '{}\n' >"$SANDBOX/service-target.json"
rm -f "$svc_dir/service.json"
ln -s "$SANDBOX/service-target.json" "$svc_dir/service.json"
run_v2_setup
jq -e '. == {}' "$SANDBOX/service-target.json" >/dev/null
rm -f "$svc_dir/service.json"
run_v2_setup AIDEVOPS_OPENCODE_V2_PORT=4555
jq -e '.port == 4555' "$svc_dir/service.json" >/dev/null
rm -f "$svc_dir/service.json"
run_v2_setup AIDEVOPS_OPENCODE_V2_PORT=notaport
jq -e '.port == 4097' "$svc_dir/service.json" >/dev/null
rm -f "$svc_dir/service.json"
run_v2_setup AIDEVOPS_OPENCODE_GLOBAL_V2=1
[[ ! -e "$svc_dir/service.json" ]] || { printf 'global V2 service.json was seeded\n' >&2; exit 1; }
jq -e '([.plugins[] | select(endswith("/v2-plugin"))] | length == 1)' \
	"$custom_v2_root/config/opencode/opencode.json" >/dev/null
# When the config entry cannot be written, the symlink remains the sole fallback.
fallback_v2_root="$SANDBOX/fallback-v2-root"
mkdir -p "$fallback_v2_root/config/opencode"
ln -s "$SANDBOX/user-guide.md" "$fallback_v2_root/config/opencode/AGENTS.md"
(
	_setup_opencode_plugins_register_file_url() { printf 'false\n'; }
	PATH="$SANDBOX/bin:$PATH" AIDEVOPS_OPENCODE_PROFILE=v2 \
		AIDEVOPS_OPENCODE_V2_ROOT="$fallback_v2_root" setup_opencode_plugins
)
[[ -L "$fallback_v2_root/config/opencode/plugins/aidevops-v2" ]]
[[ "$(readlink "$fallback_v2_root/config/opencode/AGENTS.md")" == "$SANDBOX/user-guide.md" ]] ||
	{ printf 'user-managed V2 AGENTS.md link was replaced\n' >&2; exit 1; }

printf 'export default {};\n' >"$HOME/.aidevops/agents/plugins/opencode-aidevops/index.mjs"
aidevops_opencode_profile_id() { printf '%s\n' "${AIDEVOPS_OPENCODE_PROFILE:-v1}"; }
PATH="$SANDBOX/bin:$PATH" AIDEVOPS_OPENCODE_PROFILE=v1 setup_opencode_runtime_plugins
jq -e '
  (has("plugins") | not)
  and ((.plugin | index("file:///custom/plugin.mjs")) != null)
  and ([.plugin[] | select(endswith("/index.mjs"))] | length == 1)
' "$config" >/dev/null
v1_symlink="$HOME/.config/opencode/plugins/opencode-aidevops"
[[ -L "$v1_symlink" ]]
[[ "$(readlink "$v1_symlink")" == "$HOME/.aidevops/agents/plugins/opencode-aidevops" ]]
jq -e '([.plugins[] | select(endswith("/v2-plugin"))] | length == 1)' "$v2_config" >/dev/null
# GH#32738: a V1 pass started from an opencode2 shell inherits the shim's V2
# config env. The V1 pass alone (no V2 pass to repair it afterwards) must leave
# the V2 config and plugins dir alone and still target the V1 config.
v2_config_before=$(<"$v2_config")
PATH="$SANDBOX/bin:$PATH" AIDEVOPS_OPENCODE_PROFILE=v1 AIDEVOPS_INSTALL_OPENCODE2_PREVIEW=0 \
	OPENCODE_CONFIG="$v2_config" OPENCODE_CONFIG_DIR="${v2_config%/*}" \
	XDG_CONFIG_HOME="$HOME/.aidevops/runtimes/opencode-v2/config" setup_opencode_runtime_plugins
[[ "$(<"$v2_config")" == "$v2_config_before" ]] ||
	{ printf 'V1 plugin pass rewrote the V2 config from ambient V2 env\n' >&2; exit 1; }
[[ ! -e "$v2_plugins_dir/opencode-aidevops" && ! -L "$v2_plugins_dir/opencode-aidevops" ]] ||
	{ printf 'V1 plugin pass linked the V1 plugin into the V2 plugins dir\n' >&2; exit 1; }
[[ "$(readlink "$v1_symlink")" == "$HOME/.aidevops/agents/plugins/opencode-aidevops" ]]
jq -e '([.plugin[] | select(endswith("/index.mjs"))] | length == 1)' "$config" >/dev/null
# A redeploy's V2 pass removes V1 link residue from the V2 plugins dir.
ln -s "$HOME/.aidevops/agents/plugins/opencode-aidevops" "$v2_plugins_dir/opencode-aidevops"
PATH="$SANDBOX/bin:$PATH" AIDEVOPS_OPENCODE_PROFILE=v2 setup_opencode_plugins
[[ ! -e "$v2_plugins_dir/opencode-aidevops" && ! -L "$v2_plugins_dir/opencode-aidevops" ]] ||
	{ printf 'V1 plugin link remained in the V2 plugins dir\n' >&2; exit 1; }
ambient_v2_config="$SANDBOX/ambient-v2.json"
printf '{"plugins":["file:///ambient-v2.mjs"]}\n' >"$ambient_v2_config"
PATH="$SANDBOX/bin:$PATH" AIDEVOPS_OPENCODE_PROFILE=v2 \
	OPENCODE_CONFIG="$ambient_v2_config" XDG_CONFIG_HOME="$SANDBOX/ambient-v2-xdg" \
	setup_opencode_runtime_plugins
jq -e '
  (.plugins | index("file:///ambient-v2.mjs")) != null
  and ([.plugins[] | select(contains("opencode-aidevops"))] | length == 0)
  and (has("plugin") | not)
' "$ambient_v2_config" >/dev/null
jq -e '([.plugin[] | select(endswith("/index.mjs"))] | length == 1)' "$config" >/dev/null

for helper in "$REPO_ROOT/.agents/scripts/setup/_common.sh" "$REPO_ROOT/.agents/scripts/setup/_runtime_helpers.sh"; do
	xdg_root="$SANDBOX/xdg-$(basename "$helper")"
	mkdir -p "$xdg_root/opencode"
	printf '{}\n' >"$xdg_root/opencode/opencode.json"
	resolved=$(
		unset _SETUP_RUNTIME_HELPERS_LOADED
		# shellcheck source=/dev/null
		source "$helper"
		XDG_CONFIG_HOME="$xdg_root" find_opencode_config
	)
	[[ "$resolved" == "$xdg_root/opencode/opencode.json" ]]
done

# GH#33046: another tool's per-process OPENCODE_CONFIG must never become a
# setup write target; user-owned and opted-in locations stay honoured.
user_config="$HOME/.config/opencode/opencode.json"
mkdir -p "${user_config%/*}"
[[ -f "$user_config" ]] || printf '{}\n' >"$user_config"
foreign_config="$SANDBOX/foreign-tool/analysis-opencode.json"
mkdir -p "${foreign_config%/*}"
printf '{"agent":{"image-analyzer":{"permission":{"*":"deny"}}}}\n' >"$foreign_config"
foreign_before=$(<"$foreign_config")
dotfiles_config="$SANDBOX/dotfiles/opencode.json"
mkdir -p "${dotfiles_config%/*}"
printf '{}\n' >"$dotfiles_config"
for helper in "$REPO_ROOT/.agents/scripts/setup/_common.sh" "$REPO_ROOT/.agents/scripts/setup/_runtime_helpers.sh"; do
	resolved_set=$(
		unset _SETUP_RUNTIME_HELPERS_LOADED
		# shellcheck source=/dev/null
		source "$helper"
		printf '%s|' "$(OPENCODE_CONFIG="$foreign_config" find_opencode_config 2>/dev/null)"
		printf '%s|' "$(OPENCODE_CONFIG_DIR="${foreign_config%/*}" find_opencode_config 2>/dev/null)"
		printf '%s|' "$(OPENCODE_CONFIG="$user_config" find_opencode_config 2>/dev/null)"
		printf '%s|' "$(AIDEVOPS_OPENCODE_USER_CONFIG="$dotfiles_config" OPENCODE_CONFIG="$dotfiles_config" find_opencode_config 2>/dev/null)"
		printf '%s' "$(AIDEVOPS_OPENCODE_USER_CONFIG="${dotfiles_config%/*}" find_opencode_config 2>/dev/null)"
	)
	expected_set="${user_config}|${user_config}|${user_config}|${dotfiles_config}|${dotfiles_config}"
	[[ "$resolved_set" == "$expected_set" ]] ||
		{ printf '%s resolved ambient configs unexpectedly: %s\n' "$(basename "$helper")" "$resolved_set" >&2; exit 1; }
done
notice=$(
	unset -f find_opencode_config
	# shellcheck source=/dev/null
	source "$REPO_ROOT/.agents/scripts/setup/_common.sh"
	OPENCODE_CONFIG="$foreign_config" find_opencode_config 2>&1 >/dev/null || true
)
[[ "$notice" == *"AIDEVOPS_OPENCODE_USER_CONFIG"* ]] ||
	{ printf 'foreign ambient config skip was silent\n' >&2; exit 1; }
(
	# Exercise the real resolver, not the stub used by the earlier passes.
	unset -f find_opencode_config
	# shellcheck source=/dev/null
	source "$REPO_ROOT/.agents/scripts/setup/_common.sh"
	PATH="$SANDBOX/bin:$PATH" AIDEVOPS_OPENCODE_PROFILE=v1 AIDEVOPS_INSTALL_OPENCODE2_PREVIEW=0 \
		OPENCODE_CONFIG="$foreign_config" setup_opencode_runtime_plugins
) >/dev/null 2>&1
[[ "$(<"$foreign_config")" == "$foreign_before" ]] ||
	{ printf 'V1 plugin pass rewrote a foreign OPENCODE_CONFIG\n' >&2; exit 1; }
jq -e '([.plugin[] | select(endswith("/opencode-aidevops/index.mjs"))] | length == 1)' "$user_config" >/dev/null ||
	{ printf 'V1 plugin pass did not register in the user config\n' >&2; exit 1; }

grep -Eq '_time_step .* setup_opencode_runtimes$' "$REPO_ROOT/.agents/scripts/setup/modules/setup-execution.sh"
grep -Eq 'confirm_step .*setup_opencode_runtimes$' "$REPO_ROOT/.agents/scripts/setup/modules/setup-execution.sh"
grep -Eq '_time_step .* setup_opencode_runtime_plugins$' "$REPO_ROOT/.agents/scripts/setup/modules/setup-execution.sh"
grep -Eq 'confirm_step .*setup_opencode_runtime_plugins$' "$REPO_ROOT/.agents/scripts/setup/modules/setup-execution.sh"

# A redeploy must restart a running V2 background service (stale plugin
# resolution drops provider OAuth hooks) but never the service hosting setup.
# shellcheck source=/dev/null
source "$REPO_ROOT/.agents/scripts/setup/modules/agent-deploy.sh"
set +e
service_state="$SANDBOX/v2-state"
restart_log="$SANDBOX/v2-restart.log"
mkdir -p "$service_state/opencode"
cat >"$SANDBOX/bin/opencode2-service" <<SHIM
#!/usr/bin/env bash
printf '%s\n' "\$*" >>"$restart_log"
exit 0
SHIM
chmod +x "$SANDBOX/bin/opencode2-service"
printf '%s\n' "$SANDBOX/bin/opencode2-service" >"$HOME/.aidevops/.opencode-v2-bin-resolved"
sleep 30 &
fake_service_pid=$!
printf '{"pid":%s}\n' "$fake_service_pid" >"$service_state/opencode/service.json"
# GH#43690: missing heartbeat fails closed (must defer instead of restarting).
OPENCODE_DB_ACTIVITY_DIR="$SANDBOX/absent-activity" \
	AIDEVOPS_OPENCODE_V2_STATE_HOME="$service_state" _restart_opencode_v2_service_after_deploy
[[ ! -s "$restart_log" ]] || { printf 'V2 service restarted without activity heartbeat\n' >&2; exit 1; }
# With fresh idle heartbeat and verified idle API probe, restart proceeds.
v2_activity_dir="$SANDBOX/v2-activity"
mkdir -p "$v2_activity_dir"
printf '{"pid":%s,"busy_sessions":0,"background_jobs":0,"last_activity_epoch":%s,"updated_epoch":%s}\n' \
	"$fake_service_pid" "$(($(date +%s) - 600))" "$(date +%s)" >"$v2_activity_dir/${fake_service_pid}-svc.json"
printf '#!/usr/bin/env bash\nexit 0\n' >"$SANDBOX/bin/probe-idle"
chmod +x "$SANDBOX/bin/probe-idle"
OPENCODE_DB_ACTIVITY_DIR="$v2_activity_dir" \
	OPENCODE_V2_UPGRADE_SERVICE_PROBE_CMD="$SANDBOX/bin/probe-idle" \
	AIDEVOPS_OPENCODE_V2_STATE_HOME="$service_state" _restart_opencode_v2_service_after_deploy
grep -Fxq 'service restart' "$restart_log" || { printf 'running V2 service was not restarted\n' >&2; exit 1; }
: >"$restart_log"
AIDEVOPS_SKIP_OPENCODE_V2_SERVICE_RESTART=1 OPENCODE_DB_ACTIVITY_DIR="$v2_activity_dir" \
	OPENCODE_V2_UPGRADE_SERVICE_PROBE_CMD="$SANDBOX/bin/probe-idle" \
	AIDEVOPS_OPENCODE_V2_STATE_HOME="$service_state" _restart_opencode_v2_service_after_deploy
printf '{"pid":%s}\n' "$$" >"$service_state/opencode/service.json"
OPENCODE_DB_ACTIVITY_DIR="$v2_activity_dir" \
	OPENCODE_V2_UPGRADE_SERVICE_PROBE_CMD="$SANDBOX/bin/probe-idle" \
	AIDEVOPS_OPENCODE_V2_STATE_HOME="$service_state" _restart_opencode_v2_service_after_deploy
kill "$fake_service_pid" 2>/dev/null
wait "$fake_service_pid" 2>/dev/null || true
printf '{"pid":%s}\n' "$fake_service_pid" >"$service_state/opencode/service.json"
OPENCODE_DB_ACTIVITY_DIR="$v2_activity_dir" \
	OPENCODE_V2_UPGRADE_SERVICE_PROBE_CMD="$SANDBOX/bin/probe-idle" \
	AIDEVOPS_OPENCODE_V2_STATE_HOME="$service_state" _restart_opencode_v2_service_after_deploy
[[ ! -s "$restart_log" ]] || { printf 'V2 service restarted when it must be skipped\n' >&2; exit 1; }
set -e

# A validated native executable at its own launcher path is backed up to a
# framework-owned path and wrapped, instead of failing the stage.
_native_case() {
	local profile="$1" name="$2" version="$3" help_text="$4" case_home="$SANDBOX/native-$2"
	mkdir -p "$case_home/.local/bin"
	cat >"$case_home/.local/bin/$name" <<SHIM
#!/usr/bin/env bash
[[ "\${1:-}" == "--version" ]] && printf '$version\n'
[[ "\${1:-}" == "--help" ]] && printf '$help_text\n'
exit 0
SHIM
	chmod +x "$case_home/.local/bin/$name"
	(
		export HOME="$case_home"
		export AIDEVOPS_OPENCODE_PROFILE="$profile"
		# Model "no other opencode installed" regardless of the host PATH.
		_setup_find_valid_opencode_binary() { return 1; }
		stable=$(_setup_ensure_opencode_stable_shim "$HOME/.local/bin/$name")
		[[ "$stable" == "$HOME/.local/bin/$name" ]]
		[[ "$("$stable" --version)" == "$version" ]]
		[[ -x "$HOME/.aidevops/opencode-native/$name" ]]
		grep -Fq "opencode-native/$name" "$stable"
	) || { printf 'native %s executable at launcher path was not accepted\n' "$name" >&2; exit 1; }
	return 0
}
_native_case v2 opencode2 'opencode v2.3.0' $'OpenCode command line interface\nrun  Run OpenCode with a message'
_native_case v1 opencode '1.18.29' 'opencode run [message]'

# V2 shim v5 must preserve isolated XDG dirs for headless/pure/standalone
# callers (so headless workers and canaries never write to the shared interactive
# V2 DB) while keeping interactive launches isolated from V1 ~/.local/share.
shim_probe_bin="$SANDBOX/bin/opencode2-env-probe"
cat >"$shim_probe_bin" <<'SHIM'
#!/usr/bin/env bash
printf 'DATA=%s|CONFIG=%s|CACHE=%s|STATE=%s|OC_CFG=%s\n' \
	"$XDG_DATA_HOME" "$XDG_CONFIG_HOME" "$XDG_CACHE_HOME" "$XDG_STATE_HOME" "$OPENCODE_CONFIG"
SHIM
chmod +x "$shim_probe_bin"
shim_v5="$SANDBOX/opencode2-shim-v5"
_setup_write_opencode_v2_shim "$shim_v5" "$shim_probe_bin" "$SANDBOX/bin"
chmod +x "$shim_v5"
iso_root="$SANDBOX/isolated-worker"
out_interactive=$(XDG_DATA_HOME="$HOME/.local/share" XDG_CONFIG_HOME="$HOME/.config" \
	XDG_CACHE_HOME="$HOME/.cache" XDG_STATE_HOME="$HOME/.local/state" \
	"$shim_v5" --auto)
[[ "$out_interactive" == "DATA=$HOME/.aidevops/runtimes/opencode-v2/data|CONFIG=$HOME/.aidevops/runtimes/opencode-v2/config|CACHE=$HOME/.aidevops/runtimes/opencode-v2/cache|STATE=$HOME/.aidevops/runtimes/opencode-v2/state|OC_CFG=$HOME/.aidevops/runtimes/opencode-v2/config/opencode/opencode.json" ]] ||
	{ printf 'interactive V2 shim did not isolate from V1 XDG: %s\n' "$out_interactive" >&2; exit 1; }
out_headless=$(AIDEVOPS_HEADLESS=1 XDG_DATA_HOME="$iso_root/data" XDG_CONFIG_HOME="$iso_root/config" \
	XDG_CACHE_HOME="$iso_root/cache" XDG_STATE_HOME="$iso_root/state" \
	"$shim_v5" run --standalone "ping")
[[ "$out_headless" == "DATA=$iso_root/data|CONFIG=$iso_root/config|CACHE=$iso_root/cache|STATE=$iso_root/state|OC_CFG=$iso_root/config/opencode/opencode.json" ]] ||
	{ printf 'headless standalone V2 shim clobbered isolated XDG: %s\n' "$out_headless" >&2; exit 1; }
out_pure=$(OPENCODE_PURE=1 XDG_DATA_HOME="$iso_root/pure-data" XDG_CONFIG_HOME="$iso_root/pure-cfg" \
	"$shim_v5" run "ping")
[[ "$out_pure" == "DATA=$iso_root/pure-data|CONFIG=$iso_root/pure-cfg|"* ]] ||
	{ printf 'OPENCODE_PURE V2 shim clobbered isolated XDG: %s\n' "$out_pure" >&2; exit 1; }
out_standalone_v1_xdg=$(XDG_DATA_HOME="$HOME/.local/share" "$shim_v5" run --standalone "ping")
[[ "$out_standalone_v1_xdg" == "DATA=$HOME/.aidevops/runtimes/opencode-v2/data|"* ]] ||
	{ printf 'standalone V2 shim leaked into V1 ~/.local/share: %s\n' "$out_standalone_v1_xdg" >&2; exit 1; }

# GH#43210: V2 shim v10 permits a verified Buzz runtime anchor config root for
# remote ACP while still rejecting unanchored arbitrary XDG_CONFIG_HOME overrides.
buzz_anchor_dir="$SANDBOX/buzz-anchor"
mkdir -p "$buzz_anchor_dir/opencode-config/opencode"
printf '{"schema_version":2,"opencode_profile":"v2"}\n' >"$buzz_anchor_dir/buzz-runtime-anchor-v1.json"
out_buzz_anchor=$(AIDEVOPS_REMOTE_INTERFACE=1 \
	AIDEVOPS_REMOTE_RUNTIME_ANCHOR="$buzz_anchor_dir" \
	AIDEVOPS_OPENCODE_V2_CONFIG_HOME="$buzz_anchor_dir/opencode-config" \
	"$shim_v5" acp)
[[ "$out_buzz_anchor" == "DATA=$HOME/.aidevops/runtimes/opencode-v2/data|CONFIG=$buzz_anchor_dir/opencode-config|"* ]] ||
	{ printf 'V2 shim rejected valid Buzz runtime anchor config root: %s\n' "$out_buzz_anchor" >&2; exit 1; }
if AIDEVOPS_REMOTE_INTERFACE=1 AIDEVOPS_OPENCODE_V2_CONFIG_HOME="$SANDBOX/unanchored-cfg" "$shim_v5" acp >/dev/null 2>&1; then
	printf 'V2 shim accepted unanchored remote ACP config override\n' >&2
	exit 1
fi

# GH#43206: persistent V1 retirement opt-in (AIDEVOPS_OPENCODE_V1=retired or
# settings.json opencode.v1="retired") points ~/.local/bin/opencode at opencode2,
# keeps V1 at ~/.local/bin/opencode1 when installed, stays idempotent, skips V1
# reinstall/service/maintenance, resolves opencode1 in headless v1 fallback,
# reports "v1: retired" in status, and rolls back cleanly with AIDEVOPS_OPENCODE_PROFILE=v1.
(
	set -euo pipefail
	retire_home="$SANDBOX/retire-v1-home"
	retire_upstream="$SANDBOX/retire-upstream-bin"
	mkdir -p "$retire_home/.local/bin" "$retire_home/.config/aidevops" "$retire_upstream"
	cat >"$retire_upstream/opencode" <<'SHIM'
#!/usr/bin/env bash
[[ "${1:-}" == "--version" ]] && printf '1.19.6\n'
[[ "${1:-}" == "--help" ]] && printf 'opencode run [message]\n'
exit 0
SHIM
	cat >"$retire_upstream/opencode2" <<'SHIM'
#!/usr/bin/env bash
[[ "${1:-}" == "--version" ]] && printf 'opencode v2.5.1\n'
[[ "${1:-}" == "--help" ]] && printf 'OpenCode command line interface\nrun  Run OpenCode with a message\n'
exit 0
SHIM
	chmod +x "$retire_upstream/opencode" "$retire_upstream/opencode2"
	printf '{"opencode":{"v1":"retired"}}\n' >"$retire_home/.config/aidevops/settings.json"
	export HOME="$retire_home"
	export PATH="$retire_home/.local/bin:$retire_upstream:$PATH"
	unset AIDEVOPS_OPENCODE_V1 AIDEVOPS_OPENCODE_PROFILE OPENCODE_BIN
	aidevops_opencode_profile_id() { printf '%s\n' "${AIDEVOPS_OPENCODE_PROFILE:-v2}"; }
	_setup_opencode_v2_install_binary() { printf '%s\n' "$retire_upstream/opencode2"; return 0; }
	_setup_opencode_binary_is_ephemeral() { return 1; }
	npm_global_install() { touch "$SANDBOX/retire-unexpected-install"; return 1; }
	setup_opencode_runtimes
	[[ ! -e "$SANDBOX/retire-unexpected-install" ]]
	grep -Fq '# aidevops-opencode-v1-retired-shim' "$retire_home/.local/bin/opencode"
	[[ "$("$retire_home/.local/bin/opencode" --version)" == "opencode v2.5.1" ]]
	[[ "$("$retire_home/.local/bin/opencode1" --version)" == "1.19.6" ]]
	# Second run is completely idempotent (checksums of both shims unchanged).
	ck_oc=$(cksum "$retire_home/.local/bin/opencode")
	ck_oc1=$(cksum "$retire_home/.local/bin/opencode1")
	setup_opencode_runtimes
	[[ "$(cksum "$retire_home/.local/bin/opencode")" == "$ck_oc" ]]
	[[ "$(cksum "$retire_home/.local/bin/opencode1")" == "$ck_oc1" ]]
	# GH#43391: regenerating opencode2 with the retired-V1 shim as input must
	# keep the real runtime target and work under Tabby recovery without looping.
	_setup_ensure_opencode_stable_shim "$retire_home/.local/bin/opencode" >/dev/null
	[[ "$(_setup_opencode_managed_shim_target "$retire_home/.local/bin/opencode2")" == "$retire_upstream/opencode2" ]]
	[[ "$(AIDEVOPS_TABBY_V2_RECOVERY=1 "$retire_home/.local/bin/opencode2" --version)" == "opencode v2.5.1" ]]
	# V1 service reconciliation is skipped when V1 is retired.
	svc_marker="$SANDBOX/retire-v1-svc-ran"
	mkdir -p "$retire_home/.aidevops/agents/scripts"
	printf '#!/usr/bin/env python3\nimport pathlib; pathlib.Path("%s").write_text("ran")\n' "$svc_marker" \
		>"$retire_home/.aidevops/agents/scripts/opencode-service-helper.py"
	setup_opencode_service
	[[ ! -e "$svc_marker" ]]
	# Headless V1 profile fallback resolves opencode1 when opencode is the retired-V1 shim.
	(
		# shellcheck source=/dev/null
		source "$REPO_ROOT/.agents/scripts/headless-runtime-profile.sh"
		_headless_resolve_profile_opencode_bin v1 "" path
		[[ "$_HEADLESS_RESOLVED_OPENCODE_BIN" == "$retire_home/.local/bin/opencode1" ]]
	)
	# Status reports `v1: retired` without emitting the global-V2 switch warning.
	status_out=$(AIDEVOPS_AGENTS_DIR="$REPO_ROOT/.agents" \
		bash "$REPO_ROOT/.agents/scripts/opencode-runtime-switch-helper.sh" status 2>&1)
	[[ "$status_out" == *"v1: retired"* ]]
	[[ "$status_out" != *"The global opencode is the OpenCode 2 preview"* ]]
	# Removing V1 binary does not prompt or trigger V1 reinstall when retired.
	rm -f "$retire_upstream/opencode" "$retire_home/.local/bin/opencode1"
	setup_prompt() { touch "$SANDBOX/retire-unexpected-prompt"; }
	setup_opencode_runtimes
	[[ ! -e "$SANDBOX/retire-unexpected-prompt" && ! -e "$SANDBOX/retire-unexpected-install" ]]
	# Restore upstream V1 binary and verify explicit rollback restores V1 at opencode.
	cat >"$retire_upstream/opencode" <<'SHIM'
#!/usr/bin/env bash
[[ "${1:-}" == "--version" ]] && printf '1.19.6\n'
[[ "${1:-}" == "--help" ]] && printf 'opencode run [message]\n'
exit 0
SHIM
	chmod +x "$retire_upstream/opencode"
	AIDEVOPS_OPENCODE_PROFILE=v1 AIDEVOPS_INSTALL_OPENCODE2_PREVIEW=0 setup_opencode_runtimes
	[[ "$("$retire_home/.local/bin/opencode" --version)" == "1.19.6" ]]
	if grep -Fq '# aidevops-opencode-v1-retired-shim' "$retire_home/.local/bin/opencode"; then
		printf 'rollback did not replace retired-V1 shim\n' >&2
		exit 1
	fi
)

printf 'OpenCode V2 setup tests passed\n'
