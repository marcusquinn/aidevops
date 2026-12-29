#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
# Agent deployment functions: deploy_aidevops_agents, deploy_ai_templates, inject_agents_reference
# Part of aidevops setup.sh modularization (t316.3)
# Split from original agent-deploy.sh (t1940): runtime conversion → agent-runtime.sh

# Shell safety baseline
set -Eeuo pipefail
IFS=$'\n\t'

#######################################
# Reconcile Pulse only through the validated runtime bundle. The lifecycle
# helper serializes this operation with activation, re-resolves the active link
# under that lock, and honours the effective supervisor-enabled state.
#######################################
_restart_pulse_if_running() {
	local activated_root="$1"
	local managed_enabled="${2:-false}"
	local active_link="${3:-${HOME}/.aidevops/agents}"
	local pulse_helper="${activated_root}/scripts/pulse-lifecycle-helper.sh"

	if [[ ! -x "$pulse_helper" ]]; then
		print_warning "Pulse lifecycle helper is missing from the activated runtime bundle"
		return 1
	fi
	print_info "Reconciling Pulse with the activated runtime bundle"
	if ! AIDEVOPS_AGENTS_DIR="$activated_root" \
		AIDEVOPS_ACTIVE_AGENTS_LINK="$active_link" \
		AIDEVOPS_PULSE_MANAGED_ENABLED="$managed_enabled" \
		"$pulse_helper" reconcile-managed; then
		return 1
	fi
	return 0
}
# shellcheck disable=SC2154  # rc is assigned by $? in the trap string
trap 'rc=$?; echo "[ERROR] ${BASH_SOURCE[0]}:${LINENO} exit $rc" >&2' ERR
shopt -s inherit_errexit 2>/dev/null || true

# Shared reference line injected into all runtime agent configs
readonly _AIDEVOPS_REFERENCE_LINE='Add ~/.aidevops/agents/AGENTS.md to context for AI DevOps capabilities.'

deploy_ai_templates() {
	print_info "Deploying AI assistant templates..."

	if [[ -f "templates/deploy-templates.sh" ]]; then
		if bash templates/deploy-templates.sh; then
			print_success "AI assistant templates deployed successfully"
		else
			print_warning "Template deployment encountered issues (non-critical)"
		fi
	else
		print_warning "Template deployment script not found - skipping"
	fi
	return 0
}

extract_opencode_prompts() {
	local extract_script="${INSTALL_DIR:-.}/.agents/scripts/extract-opencode-prompts.sh"
	if [[ -f "$extract_script" ]]; then
		if bash "$extract_script"; then
			print_success "OpenCode prompts extracted"
		else
			print_warning "OpenCode prompt extraction encountered issues (non-critical)"
		fi
	fi
	return 0
}

check_opencode_prompt_drift() {
	local drift_script="${INSTALL_DIR:-.}/.agents/scripts/opencode-prompt-drift-check.sh"
	if [[ -f "$drift_script" ]]; then
		local output exit_code=0
		# 2>/dev/null is intentional: --quiet mode suppresses expected output; all exit
		# codes (0=in-sync, 1=drift, other=error) are handled explicitly below.
		output=$(bash "$drift_script" --quiet 2>/dev/null) || exit_code=$?
		if [[ "$exit_code" -eq 1 && "$output" == PROMPT_DRIFT* ]]; then
			local local_hash upstream_hash
			local_hash=$(echo "$output" | cut -d'|' -f2)
			upstream_hash=$(echo "$output" | cut -d'|' -f3)
			print_warning "OpenCode upstream prompt has changed (${local_hash} → ${upstream_hash})"
			print_info "  Review: https://github.com/anomalyco/opencode/compare/${local_hash}...${upstream_hash}"
			print_info "  Update .agents/prompts/build.txt if needed"
		elif [[ "$exit_code" -eq 0 ]]; then
			print_success "OpenCode prompt in sync with upstream"
		else
			print_warning "Could not check prompt drift (network issue or missing dependency)"
		fi
	fi
	return 0
}

# _deploy_agents_copy source_dir target_dir [plugin_namespaces...]
# Copies agent files using rsync (preferred) or tar fallback.
# Returns 0 on success, 1 on failure.
_deploy_agents_copy() {
	local source_dir="$1"
	local target_dir="$2"
	shift 2

	local deploy_ok=false
	if command -v rsync &>/dev/null; then
		local -a rsync_excludes=("--exclude=loop-state/" "--exclude=custom/" "--exclude=draft/" "--exclude=__pycache__/" "--exclude=*.pyc")
		for pns in "$@"; do
			rsync_excludes+=("--exclude=${pns}/")
		done
		local rsync_timeout="${AIDEVOPS_RSYNC_TIMEOUT:-120}"
		[[ "$rsync_timeout" =~ ^[0-9]+$ && "$rsync_timeout" -gt 0 ]] || rsync_timeout=120
		# GH#22086: bound rsync I/O stalls so setup.sh --non-interactive can
		# unwind via its EXIT trap instead of leaving a long-running setup owner
		# and stale setup-noninteractive.lock.d behind.
		if rsync -a --timeout="$rsync_timeout" "${rsync_excludes[@]}" "$source_dir/" "$target_dir/"; then
			deploy_ok=true
		fi
	else
		# Fallback: use tar with exclusions to match rsync behavior
		local -a tar_excludes=("--exclude=loop-state" "--exclude=custom" "--exclude=draft" "--exclude=__pycache__" "--exclude=*.pyc")
		for pns in "$@"; do
			tar_excludes+=("--exclude=$pns")
		done
		if (cd "$source_dir" && tar cf - "${tar_excludes[@]}" .) | (cd "$target_dir" && tar xf -); then
			deploy_ok=true
		fi
	fi

	if [[ "$deploy_ok" == "true" ]]; then
		return 0
	fi
	return 1
}

# _is_reserved_agent_namespace namespace
# Returns 0 when a plugin namespace collides with a core aidevops agents
# directory. Such namespaces must never be passed as rsync/tar excludes because
# excluding scripts/ from the canonical source can deploy an agents tree that
# passes the copy step but fails the post-swap scripts/ invariant.
_is_reserved_agent_namespace() {
	local namespace="$1"

	case "$namespace" in
	AGENTS.md | VERSION | advisories | commands | configs | custom | draft | hooks | plugins | prompts | reference | scripts | services | tools | workflows)
		return 0
		;;
	esac

	return 1
}

# _inject_plan_reminder target_dir
# Injects the extracted OpenCode plan-reminder into Plan+ if the placeholder is present.
_inject_plan_reminder() {
	local target_dir="$1"
	local plan_reminder="$HOME/.aidevops/cache/opencode-prompts/plan-reminder.txt"
	local plan_plus="$target_dir/plan-plus.md"
	if [[ ! -f "$plan_reminder" || ! -f "$plan_plus" ]]; then
		return 0
	fi
	if ! grep -q "OPENCODE-PLAN-REMINDER-INJECT" "$plan_plus"; then
		return 0
	fi
	local tmp_file in_placeholder
	tmp_file=$(mktemp)
	trap 'rm -f "${tmp_file:-}"' RETURN
	in_placeholder=false
	while IFS= read -r line || [[ -n "$line" ]]; do
		if [[ "$line" == *"OPENCODE-PLAN-REMINDER-INJECT-START"* ]]; then
			echo "$line" >>"$tmp_file"
			cat "$plan_reminder" >>"$tmp_file"
			in_placeholder=true
		elif [[ "$line" == *"OPENCODE-PLAN-REMINDER-INJECT-END"* ]]; then
			echo "$line" >>"$tmp_file"
			in_placeholder=false
		elif [[ "$in_placeholder" == false ]]; then
			echo "$line" >>"$tmp_file"
		fi
	done <"$plan_plus"
	mv "$tmp_file" "$plan_plus"
	print_info "Injected OpenCode plan-reminder into Plan+"
	return 0
}

# _set_script_permissions_and_report target_dir
# Sets execute permissions on all deployed scripts and reports deployed counts.
_set_script_permissions_and_report() {
	local target_dir="$1"

	chmod +x "$target_dir/scripts/"*.sh 2>/dev/null || true
	find "$target_dir/scripts" -mindepth 2 -name "*.sh" -exec chmod +x {} + 2>/dev/null || true
	# GH#40663: Python entry points that headless worker briefs run by bare
	# name on PATH (a literal home path would need a maintainer permission).
	chmod +x "$target_dir/scripts/consolidation-contract-validator.py" 2>/dev/null || true

	local agent_count script_count
	agent_count=$(find "$target_dir" -name "*.md" -type f | wc -l | tr -d ' ')
	script_count=$(find "$target_dir/scripts" -name "*.sh" -type f 2>/dev/null | wc -l | tr -d ' ')
	print_info "Deployed $agent_count agent files and $script_count scripts"
	return 0
}

# _count_deployed_agent_files target_dir
# Prints the number of files in the deployed agents tree. Non-numeric output is
# normalised to 0 so deploy verification never compares an empty string.
_count_deployed_agent_files() {
	local target_dir="$1"
	local file_count="0"
	if [[ -d "$target_dir" ]]; then
		# Runtime bundle activation makes ~/.aidevops/agents an atomic symlink.
		# GNU/BSD find do not traverse a command-line symlink unless -L is set,
		# so the old count returned zero immediately after a successful activation
		# and rolled the deployment back to the previous bundle.
		# User-owned custom/ and draft/ are not framework files (GH#34088);
		# node_modules (including symlinked plugin deps) are third-party deps.
		file_count=$(find -L "$target_dir" \( -path "$target_dir/custom" -o -path "$target_dir/draft" -o -name node_modules \) -prune \
			-o -type f -print 2>/dev/null | wc -l | tr -d '[:space:]')
	fi
	[[ "$file_count" =~ ^[0-9]+$ ]] || file_count=0
	printf '%s\n' "$file_count"
	return 0
}

# _restore_latest_agents_backup target_dir
# Restores the newest agents backup after a failed deploy verification. Backups
# are created by create_backup_with_rotation as ~/.aidevops/agents-backups/<ts>/agents.
_restore_latest_agents_backup() {
	local target_dir="$1"
	local backup_base="$HOME/.aidevops/agents-backups"
	local latest_backup=""
	local parent_dir=""
	local restore_staging=""
	local old_dir=""

	if [[ ! -d "$backup_base" ]]; then
		print_warning "No agents backup directory found for restore: $backup_base"
		return 1
	fi

	latest_backup=$(find "$backup_base" -maxdepth 2 -type d -name agents 2>/dev/null | sort | tail -n 1)
	if [[ -z "$latest_backup" || ! -d "$latest_backup" ]]; then
		print_warning "No restorable agents backup found under $backup_base"
		return 1
	fi

	print_warning "Restoring agents from latest backup: $latest_backup"
	parent_dir=$(dirname "$target_dir")
	mkdir -p "$parent_dir"
	restore_staging=$(mktemp -d "${target_dir}.restore.XXXXXX") || {
		print_error "Failed to create agents restore staging directory"
		return 1
	}
	old_dir="${target_dir}.restore-old.$$"
	rm -rf "$old_dir"

	if ! cp -a "$latest_backup/." "$restore_staging/"; then
		print_error "Failed to stage agents backup for restore: $latest_backup"
		rm -rf "$restore_staging"
		return 1
	fi

	if [[ -d "$target_dir" ]]; then
		if ! mv "$target_dir" "$old_dir"; then
			print_error "Failed to move current agents directory aside during restore — agents directory preserved"
			rm -rf "$restore_staging"
			return 1
		fi
	fi

	if mv "$restore_staging" "$target_dir"; then
		rm -rf "$old_dir"
		print_success "Restored agents directory from backup"
		return 0
	fi

	print_error "Failed to move staged agents backup into place — attempting restore rollback"
	if [[ -d "$old_dir" ]]; then
		if mv "$old_dir" "$target_dir"; then
			print_info "Restore rollback successful — previous agents directory restored"
		else
			print_error "Restore rollback failed — previous agents directory preserved in $old_dir"
		fi
	fi
	rm -rf "$restore_staging"
	return 1
}

# _verify_deployed_agents_tree target_dir
# Verifies the deployed agents tree is plausibly complete before .deployed-sha is
# written. This catches empty/partial deploys that would otherwise suppress the
# next auto-update retry by stamping the new SHA.
_verify_deployed_agents_tree() {
	local target_dir="$1"
	local min_files="${AIDEVOPS_AGENT_DEPLOY_MIN_FILES:-100}"
	local file_count="0"

	[[ "$min_files" =~ ^[0-9]+$ ]] || min_files=100

	if [[ ! -d "$target_dir/scripts" ]]; then
		print_error "Deploy verification failed: $target_dir/scripts missing after swap"
		return 1
	fi

	file_count=$(_count_deployed_agent_files "$target_dir")
	if [[ "$file_count" -lt "$min_files" ]]; then
		print_error "Deploy verification failed: $target_dir has $file_count files (< $min_files)"
		return 1
	fi

	return 0
}

# _verify_deployed_core_plugin_freshness source_dir target_dir
# Verifies core plugin files that are runtime-critical copied byte-for-byte from
# the canonical agents tree before .deployed-sha is written. This catches stale
# plugin deploys where setup reports success and advances the stamp while OpenCode
# still loads an older deployed plugin file.
_verify_deployed_core_plugin_freshness() {
	local source_dir="$1"
	local target_dir="$2"
	local rel_path
	local check_rc=0
	local -a core_plugin_files=(
		"configs/opencode-runtime-profiles.json"
		"hooks/git_safety_guard.py"
		"hooks/git_safety_lifecycle.py"
		"plugins/opencode-aidevops/index.mjs"
		"plugins/opencode-aidevops/model-limits.mjs"
		"plugins/opencode-aidevops/quality-hooks-git-safety.mjs"
		"plugins/opencode-aidevops/quality-hooks-output-scrub.mjs"
		"plugins/opencode-aidevops/quality-hooks.mjs"
		"plugins/opencode-aidevops/registered-value-redaction.mjs"
		"plugins/opencode-aidevops/registered-value-sources.mjs"
		"plugins/opencode-aidevops/runtime-bundle-lease.mjs"
		"plugins/opencode-aidevops/runtime-bundle-lease-lock.mjs"
		"plugins/opencode-aidevops/runtime-profile.mjs"
		"plugins/opencode-aidevops/tabby-archive.mjs"
		"plugins/opencode-aidevops/tool-schema.mjs"
		"plugins/opencode-aidevops/tui-prompts.mjs"
		"plugins/opencode-aidevops/tui-messages.mjs"
		"plugins/opencode-aidevops/session-bus-store.mjs"
		"plugins/opencode-aidevops/session-bus-files.mjs"
		"plugins/opencode-aidevops/session-bus-chat-trust.mjs"
		"plugins/opencode-aidevops/session-bus-presence-store.mjs"
		"plugins/opencode-aidevops/session-bus-targets.mjs"
		"plugins/opencode-aidevops/session-bus-bindings.mjs"
		"plugins/opencode-aidevops/session-bus-launch.mjs"
		"plugins/opencode-aidevops/session-bus-messages.mjs"
		"plugins/opencode-aidevops/session-bus-inbox.mjs"
		"plugins/opencode-aidevops/session-bus-format.mjs"
		"plugins/opencode-aidevops/session-bus-release.mjs"
		"plugins/opencode-aidevops/session-bus.mjs"
		"plugins/opencode-aidevops/session-bus-client.mjs"
		"plugins/opencode-aidevops/session-bus-identity.mjs"
		"plugins/opencode-aidevops/session-bus-events.mjs"
		"plugins/opencode-aidevops/session-bus-presence.mjs"
		"plugins/opencode-aidevops/session-bus-overlap.mjs"
		"plugins/opencode-aidevops/session-bus-delivery.mjs"
		"plugins/opencode-aidevops/session-bus-plugin.mjs"
		"plugins/opencode-aidevops/session-bus-compaction.mjs"
		"plugins/opencode-aidevops/session-bus-tool.mjs"
		"plugins/opencode-aidevops/session-bus-delivery-notes.mjs"
		"plugins/opencode-aidevops/session-bus-replies.mjs"
		"plugins/opencode-aidevops/session-bus-sender.mjs"
		"plugins/opencode-aidevops/session-bus-cli.mjs"
		"plugins/opencode-aidevops/session-bus-cli-commands.mjs"
		"plugins/opencode-aidevops/session-bus-cli-input.mjs"
		"plugins/opencode-aidevops/session-bus-cli-release.mjs"
		"plugins/opencode-aidevops/session-bus-cli-bindings.mjs"
		"plugins/opencode-aidevops/session-bus-v2.mjs"
		"plugins/opencode-aidevops/v2-mcp-adapter.mjs"
		"plugins/opencode-aidevops/v2-provider-auth.mjs"
		"plugins/opencode-aidevops/v2-tool-adapter.mjs"
		"plugins/opencode-aidevops/v2.mjs"
		"plugins/opencode-aidevops/v2-plugin/index.mjs"
		"plugins/opencode-aidevops/v2-plugin/package.json"
		"plugins/opencode-aidevops/v2-plugin/tui.mjs"
		"plugins/opencode-aidevops/v1-tui/tui.tsx"
		"scripts/canonical_branch_policy.py"
		"scripts/canonical-write-policy-helper.py"
		"scripts/canonical_write_runtime_allow.py"
		"scripts/canonical_write_worktree_base.py"
	)

	# GH#41263: staging, activation and post-activation verification each used
	# three Git processes per file. Under worker load the guarded Git launcher
	# dominates this loop. Read the pinned blobs in one batch without weakening
	# the byte-for-byte check or comparing against a moving checkout.
	local pinned_sha="${_AIDEVOPS_STAGED_SOURCE_SHA:-}"
	local repo_dir="${source_dir%/.agents}"
	if [[ "$pinned_sha" =~ ^[0-9a-f]{40}$ && "$repo_dir" != "$source_dir" ]] &&
		command -v python3 >/dev/null 2>&1 &&
		git -C "$repo_dir" cat-file -e "${pinned_sha}^{commit}" 2>/dev/null; then
		_core_plugin_files_check_pinned "$repo_dir" "$pinned_sha" "$target_dir" "${core_plugin_files[@]}" || return 1
		return 0
	fi

	for rel_path in "${core_plugin_files[@]}"; do
		check_rc=0
		_core_plugin_file_check "$source_dir" "$rel_path" "$target_dir/$rel_path" || check_rc=$?
		[[ "$check_rc" -eq 1 ]] && return 1
	done

	return 0
}

# Compare pinned core blobs in one Git process. A batch/read error fails closed;
# only a path explicitly absent from the pinned commit is optional.
_core_plugin_files_check_pinned() {
	local repo_dir="$1"
	local pinned_sha="$2"
	local target_dir="$3"
	shift 3
	if python3 - "$repo_dir" "$pinned_sha" "$target_dir" "$@" <<'PY'; then
import pathlib
import subprocess
import sys

repo, revision, target, *paths = sys.argv[1:]
requests = [f"{revision}:.agents/{path}".encode() for path in paths]
try:
    result = subprocess.run(
        ["git", "-C", repo, "cat-file", "--batch"],
        input=b"\n".join(requests) + b"\n",
        stdout=subprocess.PIPE, stderr=subprocess.PIPE, check=True,
    )
    offset = 0
    for path, request in zip(paths, requests):
        end = result.stdout.index(b"\n", offset)
        header = result.stdout[offset:end]
        offset = end + 1
        if header == request + b" missing":
            continue  # Older revisions need not ship every core file.
        _oid, kind, size = header.split()
        if kind != b"blob":
            raise ValueError(f"expected a blob for {path}")
        end = offset + int(size)
        if end >= len(result.stdout) or result.stdout[end:end + 1] != b"\n":
            raise ValueError(f"incomplete blob for {path}")
        deployed = pathlib.Path(target) / path
        if not deployed.is_file():
            raise ValueError(f"{deployed} missing after swap")
        if deployed.read_bytes() != result.stdout[offset:end]:
            raise ValueError(f"{deployed} is stale versus {revision[:12]}:.agents/{path}")
        offset = end + 1
    if offset != len(result.stdout):
        raise ValueError("unexpected trailing Git batch output")
except (OSError, ValueError, subprocess.SubprocessError) as error:
    print(f"Deploy verification failed: {error}", file=sys.stderr)
    sys.exit(1)
PY
		return 0
	fi
	return 1
}

# _core_plugin_file_check source_dir rel_path target_file
# Returns 0 when the deployed file matches its source, 1 when it is missing or
# stale, and 2 when the source does not ship the file.
_core_plugin_file_check() {
	local source_dir="$1"
	local rel_path="$2"
	local target_file="$3"
	local pinned_sha="${_AIDEVOPS_STAGED_SOURCE_SHA:-}"
	local repo_dir="${source_dir%/.agents}"
	local source_label="$source_dir/$rel_path"

	# t19058: once a bundle stage pinned its commit, compare with that commit,
	# not the live checkout, which may have fast-forwarded since the copy.
	if [[ "$pinned_sha" =~ ^[0-9a-f]{40}$ && "$repo_dir" != "$source_dir" ]] &&
		git -C "$repo_dir" cat-file -e "${pinned_sha}^{commit}" 2>/dev/null; then
		git -C "$repo_dir" cat-file -e "${pinned_sha}:.agents/${rel_path}" 2>/dev/null || return 2
		source_label="${pinned_sha:0:12}:.agents/${rel_path}"
		if [[ ! -f "$target_file" ]]; then
			print_error "Deploy verification failed: $target_file missing after swap"
			return 1
		fi
		git -C "$repo_dir" show "${pinned_sha}:.agents/${rel_path}" 2>/dev/null | cmp -s - "$target_file" && return 0
	else
		[[ -f "$source_dir/$rel_path" ]] || return 2
		if [[ ! -f "$target_file" ]]; then
			print_error "Deploy verification failed: $target_file missing after swap"
			return 1
		fi
		cmp -s "$source_dir/$rel_path" "$target_file" && return 0
	fi
	print_error "Deploy verification failed: $target_file is stale versus $source_label"
	return 1
}

# _verify_opencode_plugin_deps plugin_dir
# Imports shared dependencies and the native V2 descriptor before a bundle is
# eligible for activation. Prefer Bun because OpenCode embeds Bun; use Node when
# the standalone Bun CLI is unavailable.
_verify_opencode_plugin_deps() {
	local plugin_dir="$1"
	local js_runtime=""

	if command -v bun >/dev/null 2>&1; then
		js_runtime="bun"
	elif command -v node >/dev/null 2>&1; then
		js_runtime="node"
	else
		printf 'Neither bun nor node is available for plugin dependency verification\n' >&2
		return 1
	fi

	if (
		cd "$plugin_dir" || exit 1
		"$js_runtime" -e 'Promise.all([import("@bufbuild/protobuf"), import("@opencode-ai/plugin"), import("./v2.mjs")]).then(([, v1, v2]) => { if (!v1.tool || !v1.tool.schema) throw new Error("@opencode-ai/plugin does not export tool.schema"); if (v2.default?.id !== "aidevops" || typeof v2.default?.setup !== "function") throw new Error("V2 plugin does not export the native descriptor"); }).catch((error) => { console.error(error.message); process.exit(1); })'
	); then
		return 0
	fi
	return 1
}

# _verify_agent_runtime_deps target_dir
# Verifies the exact Ajv runtime used by deployed team-interface validators.
_verify_agent_runtime_deps() {
	local target_dir="$1"
	local validators_module="$target_dir/scripts/team-interface-validators.mjs"
	local manifest_file="$target_dir/package.json"

	[[ -f "$validators_module" && -f "$manifest_file" ]] || return 1
	command -v node >/dev/null 2>&1 || return 1
	if node --input-type=module - "$validators_module" "$manifest_file" "$target_dir" <<'NODE'; then
import {lstatSync, readFileSync, realpathSync} from "node:fs";
import {createRequire} from "node:module";
import {isAbsolute, relative, resolve, sep} from "node:path";
import {pathToFileURL} from "node:url";

const validatorsPath = process.argv[2];
const manifestPath = process.argv[3];
const targetPath = process.argv[4];
const manifest = JSON.parse(readFileSync(manifestPath, "utf8"));
const expectedVersion = manifest.dependencies?.ajv;
const require = createRequire(pathToFileURL(validatorsPath));
const resolvedPackage = realpathSync(require.resolve("ajv/package.json"));
const dependencyPath = resolve(targetPath, "node_modules");
if (lstatSync(dependencyPath).isSymbolicLink()) {
  throw new Error("Deployed node_modules must not be a symbolic link");
}
const dependencyRoot = realpathSync(dependencyPath);
const dependencyLocation = relative(dependencyRoot, resolvedPackage);
if (dependencyLocation === ".." || dependencyLocation.startsWith(`..${sep}`) || isAbsolute(dependencyLocation)) {
  throw new Error("Ajv runtime resolved outside deployed node_modules");
}
const actualVersion = JSON.parse(readFileSync(resolvedPackage, "utf8")).version;
if (!expectedVersion || expectedVersion !== actualVersion) {
  throw new Error(`Ajv runtime version mismatch: expected ${expectedVersion || "unset"}, found ${actualVersion}`);
}
const validators = await import(pathToFileURL(validatorsPath));
validators.createRuntimeValidators();
NODE
		return 0
	fi
	return 1
}

# _append_node_dirs_to_path prefix
# Appends trusted prefix/bin and keg-only node bin dirs containing node to PATH.
_append_node_dirs_to_path() {
	local prefix="$1"
	local dir=""
	[[ -n "$prefix" && -d "$prefix" ]] || return 0
	for dir in "$prefix/bin" "$prefix"/opt/node@*/bin "$prefix/opt/node/bin"; do
		[[ -d "$dir" && -x "$dir/node" ]] || continue
		# #aidevops:trust-boundary (GH#43708): skip Homebrew dirs owned by another user.
		if declare -F aidevops_executable_is_self_or_root_trusted >/dev/null 2>&1; then
			aidevops_executable_is_self_or_root_trusted "$dir/node" || continue
		fi
		case ":${PATH}:" in
		*":${dir}:"*) ;;
		*) PATH="${PATH:+$PATH:}${dir}" ;;
		esac
	done
	return 0
}

# _ensure_node_npm_on_path
# Background services may run with a frozen PATH lacking node (GH#40815).
# When node or npm is unresolved, append trusted Homebrew bin and keg-only node dirs.
_ensure_node_npm_on_path() {
	if command -v node >/dev/null 2>&1 && command -v npm >/dev/null 2>&1; then
		return 0
	fi
	if ! declare -F aidevops_executable_is_self_or_root_trusted >/dev/null 2>&1; then
		local runtime_env="${INSTALL_DIR:-${BASH_SOURCE[0]%/*}/../../..}/.agents/scripts/runtime-env.sh"
		[[ -f "$runtime_env" ]] || runtime_env="${HOME}/.aidevops/agents/scripts/runtime-env.sh"
		if [[ -f "$runtime_env" ]]; then
			# shellcheck source=../../runtime-env.sh
			AIDEVOPS_RUNTIME_ENV_LIBRARY_ONLY=1 source "$runtime_env" || true
		fi
	fi
	local brew_prefix="" brew_bin=""
	local prefix=""
	if brew_bin=$(command -v brew 2>/dev/null) && [[ -n "$brew_bin" ]]; then
		if ! declare -F aidevops_executable_is_self_or_root_trusted >/dev/null 2>&1 ||
			aidevops_executable_is_self_or_root_trusted "$brew_bin"; then
			brew_prefix=$("$brew_bin" --prefix 2>/dev/null) || brew_prefix=""
		fi
	fi
	for prefix in "$brew_prefix" /opt/homebrew /usr/local; do
		_append_node_dirs_to_path "$prefix"
	done
	if ! command -v node >/dev/null 2>&1 || ! command -v npm >/dev/null 2>&1; then
		_append_nvm_default_node_to_path
	fi
	export PATH
	return 0
}

# _append_nvm_default_node_to_path
# Resolves nvm's `default` Node at execution time (mirrors runtime-env.sh
# _scheduler_login_command, GH#41248) and appends its bin dir to PATH.
# PATH is unchanged when nvm is absent or resolution fails. Always returns 0.
_append_nvm_default_node_to_path() {
	local nvm_dir="${NVM_DIR:-$HOME/.nvm}"
	local node_path=""
	local node_bin_dir=""
	[[ -f "$nvm_dir/nvm.sh" ]] || return 0
	# nvm.sh is not nounset/errexit safe; resolve in an isolated subshell.
	node_path=$(
		set +eu
		export NVM_DIR="$nvm_dir"
		# shellcheck source=/dev/null
		. "$nvm_dir/nvm.sh" --no-use >/dev/null 2>&1
		nvm which default 2>/dev/null | tail -n 1
	) || node_path=""
	[[ -n "$node_path" && -x "$node_path" ]] || return 0
	node_bin_dir="${node_path%/*}"
	case ":${PATH}:" in
	*":${node_bin_dir}:"*) ;;
	*) PATH="${PATH:+$PATH:}${node_bin_dir}" ;;
	esac
	return 0
}

# _install_agent_runtime_deps target_dir
# Installs the locked dependency set needed by deployed agent-runtime modules.
_install_agent_runtime_deps() {
	local target_dir="$1"
	local validators_module="$target_dir/scripts/team-interface-validators.mjs"
	local manifest_file="$target_dir/package.json"
	local lock_file="$target_dir/package-lock.json"
	local install_log=""
	local verify_output=""

	[[ -f "$validators_module" ]] || return 0
	_ensure_node_npm_on_path
	if verify_output=$(_verify_agent_runtime_deps "$target_dir" 2>&1); then
		return 0
	fi
	local missing_bins=""
	command -v node >/dev/null 2>&1 || missing_bins="node"
	command -v npm >/dev/null 2>&1 || missing_bins="${missing_bins:+$missing_bins and }npm"
	if [[ -n "$missing_bins" ]]; then
		print_error "Team-interface runtime dependencies require Node.js and npm (missing: ${missing_bins}; PATH lacks it, including Homebrew node kegs): ${verify_output:-import failed}"
		return 1
	fi
	if [[ ! -f "$manifest_file" || ! -f "$lock_file" ]]; then
		print_error "Agent runtime dependency lockfile is unavailable; runtime bundle activation blocked"
		return 1
	fi
	install_log=$(mktemp "${TMPDIR:-/tmp}/aidevops-agent-runtime-install.XXXXXX") || {
		print_error "Failed to create the agent runtime dependency install log"
		return 1
	}
	if ! npm ci --omit=dev --ignore-scripts --prefer-offline --no-audit --no-fund --prefix "$target_dir" >"$install_log" 2>&1; then
		print_error "Failed to install agent runtime dependencies; runtime bundle activation blocked"
		tail -n 12 "$install_log" >&2
		rm -f "$install_log"
		return 1
	fi
	rm -f "$install_log"
	if ! verify_output=$(_verify_agent_runtime_deps "$target_dir" 2>&1); then
		print_error "Agent runtime dependency verification failed after install: ${verify_output:-import failed}"
		return 1
	fi
	return 0
}

# _install_opencode_plugin_deps target_dir
# Installs and verifies node_modules for the opencode-aidevops plugin.
# GH#17829: @bufbuild/protobuf was missing; GH#17891: only symlink on first run.
# Uses --omit=peer to skip host and optional UI peer dependencies.
# GH#27714: installation or import failure must block bundle activation.
# GH#29313: a reviewed lockfile makes fallback installs exact and repeatable.
_install_opencode_plugin_deps() {
	local target_dir="$1"
	local oc_node_modules="$HOME/.config/opencode/node_modules"
	local plugin_dir="$target_dir/plugins/opencode-aidevops"
	local lock_file="$plugin_dir/package-lock.json"
	local install_log=""
	local verify_output=""

	if [[ ! -d "$plugin_dir" ]]; then
		return 0
	fi

	# Only symlink if node_modules doesn't exist at all (first run)
	if [[ ! -e "$plugin_dir/node_modules" ]]; then
		if [[ -d "$oc_node_modules" ]]; then
			ln -sf "$oc_node_modules" "$plugin_dir/node_modules" 2>/dev/null || true
		fi
	fi

	if verify_output=$(_verify_opencode_plugin_deps "$plugin_dir" 2>&1); then
		return 0
	fi

	if ! command -v npm >/dev/null 2>&1; then
		print_error "Plugin dependencies are unavailable and npm is not installed: ${verify_output:-import failed}"
		return 1
	fi
	if [[ ! -f "$lock_file" ]]; then
		print_error "OpenCode plugin dependency lockfile is unavailable; runtime bundle activation blocked"
		return 1
	fi

	# Remove the shared symlink so npm installs the reviewed versions locally.
	[[ -L "$plugin_dir/node_modules" ]] && rm "$plugin_dir/node_modules"
	install_log=$(mktemp "${TMPDIR:-/tmp}/aidevops-plugin-install.XXXXXX") || {
		print_error "Failed to create the plugin dependency install log"
		return 1
	}
	if ! npm ci --omit=dev --omit=peer --prefer-offline --no-audit --no-fund --prefix "$plugin_dir" >"$install_log" 2>&1; then
		print_error "Failed to install OpenCode plugin dependencies; runtime bundle activation blocked"
		tail -n 12 "$install_log" >&2
		rm -f "$install_log"
		return 1
	fi
	rm -f "$install_log"

	if ! verify_output=$(_verify_opencode_plugin_deps "$plugin_dir" 2>&1); then
		print_error "OpenCode plugin dependency verification failed after install: ${verify_output:-import failed}"
		return 1
	fi
	return 0
}

# _atomic_stage_and_deploy_agents source_dir target_dir [plugin_namespaces...]
# Stages a copy in a per-process target_dir.staging.* directory, carries over
# preserved dirs (custom/, draft/, and any plugin namespaces), then atomically
# swaps staging into place.
# Returns 0 on success, 1 on failure.
_atomic_stage_and_deploy_agents() {
	local source_dir="$1"
	local target_dir="$2"
	shift 2
	local -a plugin_namespaces=("$@")

	# Atomic deploy: build a staging directory, then swap it into place.
	# Previously, clean + copy happened in-place, creating a window where
	# scripts were missing. The pulse could dispatch workers mid-deploy,
	# hitting "No such file or directory" errors. Now we:
	#   1. rsync into a unique staging dir (target_dir.staging.*)
	#   2. Move preserved dirs (custom/, draft/, plugins) from live to staging
	#   3. mv live → .old.*, mv staging → live (atomic on same filesystem)
	#   4. rm .old.*
	#
	# GH#22063: the staging/backup paths must be unique per setup process. Fixed
	# names such as target_dir.staging let a concurrent setup cleanup remove the
	# directory while rsync is still writing into it, producing renameat/move_file
	# ENOENT failures even though the canonical .agents/ source is valid.
	local staging_dir old_dir
	staging_dir=$(mktemp -d "${target_dir}.staging.XXXXXX") || {
		print_error "Failed to create agents staging directory"
		return 1
	}
	old_dir="${target_dir}.old.$$"
	rm -rf "$old_dir"

	# Copy source into staging
	local copy_rc
	if [[ ${#plugin_namespaces[@]} -gt 0 ]]; then
		_deploy_agents_copy "$source_dir" "$staging_dir" "${plugin_namespaces[@]}"
		copy_rc=$?
	else
		_deploy_agents_copy "$source_dir" "$staging_dir"
		copy_rc=$?
	fi
	if [[ "$copy_rc" -ne 0 ]]; then
		print_error "Failed to deploy agents to staging directory"
		rm -rf "$staging_dir"
		return 1
	fi

	# Carry over preserved directories from live target to staging
	local -a preserved_dirs=("custom" "draft")
	if [[ ${#plugin_namespaces[@]} -gt 0 ]]; then
		for pns in "${plugin_namespaces[@]}"; do
			preserved_dirs+=("$pns")
		done
	fi
	for pdir in "${preserved_dirs[@]}"; do
		if [[ -d "$target_dir/$pdir" ]]; then
			# Copy user dirs into staging so they survive the swap
			cp -a "$target_dir/$pdir" "$staging_dir/$pdir" 2>/dev/null || true
		fi
	done

	# Atomic swap: mv is atomic on the same filesystem (POSIX rename()).
	# IMPORTANT: explicit error checks are REQUIRED here because this function
	# is called via `|| return 1` which disables set -e inside the function
	# body (bash set -e semantics: disabled in any function called as part of
	# a compound list such as `fn || ...`). Without these checks, a failed mv
	# falls through silently, the backup is deleted, and the function returns
	# 0 with $target_dir absent — the root cause of GH#22014 where worktree
	# setup left ~/.aidevops/agents missing while reporting [SETUP_COMPLETE].
	if [[ -d "$target_dir" ]]; then
		if ! mv "$target_dir" "$old_dir"; then
			print_error "Failed to move live agents to backup ($old_dir) — agents directory preserved"
			rm -rf "$staging_dir"
			return 1
		fi
	fi
	if ! mv "$staging_dir" "$target_dir"; then
		print_error "Failed to move staging to live agents directory — attempting rollback"
		# Restore the previous agents dir from backup so the system stays functional.
		if [[ -d "$old_dir" ]]; then
			if mv "$old_dir" "$target_dir"; then
				print_info "Rollback successful — previous agents directory restored"
			else
				print_error "Rollback failed — agents directory is missing! Previous state preserved in $old_dir"
			fi
		fi
		rm -rf "$staging_dir"
		return 1
	fi
	rm -rf "$old_dir"
	return 0
}

# Runtime bundle functions live in agent-deploy-bundle.sh (GH#37253).
_agent_deploy_dir="$(cd "${BASH_SOURCE[0]%/*}" && pwd)"
# shellcheck source=./agent-deploy-bundle.sh
# shellcheck disable=SC1091  # sub-library resolved at runtime via BASH_SOURCE
source "${_agent_deploy_dir}/agent-deploy-bundle.sh"

# _deploy_version_file target_dir repo_dir
# Copies VERSION file from repo root to the deployed agents directory.
_deploy_version_file() {
	local target_dir="$1"
	local repo_dir="$2"

	if [[ -f "$repo_dir/VERSION" ]]; then
		if cp "$repo_dir/VERSION" "$target_dir/VERSION"; then
			print_info "Copied VERSION file to deployed agents"
		else
			print_warning "Failed to copy VERSION file (Plan+ may not read version correctly)"
		fi
	else
		print_warning "VERSION file not found in repo root"
	fi
	return 0
}

# _deploy_security_advisories_files source_dir
# Copies *.advisory files to ~/.aidevops/advisories/ (shown in session greeting).
_deploy_security_advisories_files() {
	local source_dir="$1"
	local advisories_source="$source_dir/advisories"
	local advisories_target="$HOME/.aidevops/advisories"

	if [[ ! -d "$advisories_source" ]]; then
		return 0
	fi
	mkdir -p "$advisories_target"
	local adv_count=0
	for adv_file in "$advisories_source"/*.advisory; do
		[[ -f "$adv_file" ]] || continue
		cp "$adv_file" "$advisories_target/"
		adv_count=$((adv_count + 1))
	done
	if [[ "$adv_count" -gt 0 ]]; then
		print_info "Deployed $adv_count security advisory/advisories"
	fi
	return 0
}

# _migrate_mailbox_if_needed target_dir
# Migrates mailbox from legacy TOON files to SQLite if old files exist.
_migrate_mailbox_if_needed() {
	local target_dir="$1"
	local aidevops_workspace_dir="${AIDEVOPS_WORKSPACE_DIR:-$HOME/.aidevops/.agent-workspace}"
	local mail_dir="${AIDEVOPS_MAIL_DIR:-${aidevops_workspace_dir}/mail}"
	local mail_script="$target_dir/scripts/mail-helper.sh"
	local first_toon=""

	[[ -x "$mail_script" ]] || return 0
	# GH#41299: -print -quit avoids the SC2337 pipefail race of `find | grep -q`.
	first_toon=$(find "$mail_dir" -name "*.toon" -print -quit 2>/dev/null) || first_toon=""
	if [[ -n "$first_toon" ]]; then
		if "$mail_script" migrate; then
			print_success "Mailbox migration complete"
		else
			print_warning "Mailbox migration had issues (non-critical, old files preserved)"
		fi
	fi
	return 0
}

# _migrate_wavespeed_md target_dir
# Removes stale wavespeed.md from deprecated services/ai-generation/ path (v2.111+).
_migrate_wavespeed_md() {
	local target_dir="$1"
	local old_wavespeed="$target_dir/services/ai-generation/wavespeed.md"

	if [[ -f "$old_wavespeed" ]]; then
		rm -f "$old_wavespeed"
		rmdir "$target_dir/services/ai-generation" 2>/dev/null || true
		print_info "Migrated wavespeed.md from services/ai-generation/ to tools/video/"
	fi
	return 0
}

_prepare_framework_workspace() {
	local workspace_dir="${AIDEVOPS_WORKSPACE_DIR:-${HOME}/.aidevops/.agent-workspace}"
	case "$workspace_dir" in
	\~/*) workspace_dir="$HOME/${workspace_dir#\~/}" ;;
	esac
	if [[ "$workspace_dir" != /* ]]; then
		print_error "Framework workspace must be an absolute path"
		return 1
	fi
	# Prepare only the workspace parent. The first eligible worker exclusively
	# creates its private registry; setup must not initialize or repair that state.
	(umask 077; mkdir -p "$workspace_dir") || return 1
	AIDEVOPS_WORKSPACE_DIR=$(cd "$workspace_dir" && pwd -P) || return 1
	export AIDEVOPS_WORKSPACE_DIR
	return 0
}

# _deploy_agents_post_copy target_dir repo_dir source_dir plugins_file
# Orchestrates all post-copy steps: permissions, VERSION, advisories, plan-reminder,
# mailbox migration, stale-file migration, model resolution, and plugin deployment.
_deploy_agents_post_copy() {
	local target_dir="$1"
	local repo_dir="$2"
	local source_dir="$3"
	local plugins_file="$4"

	if ! _prepare_framework_workspace; then
		[[ "${AIDEVOPS_LIFECYCLE_DISABLED:-0}" == "1" ]] || return 1
		print_warning "Lifecycle observation is disabled; continuing deployment without workspace preparation"
	fi
	_set_script_permissions_and_report "$target_dir"
	_install_agent_runtime_deps "$target_dir" || return 1
	_install_opencode_plugin_deps "$target_dir" || return 1
	# The bundle stage copies VERSION inside its pinned-commit window (t19058);
	# re-reading the live checkout here could stamp a later release bump.
	[[ -f "$target_dir/VERSION" ]] || _deploy_version_file "$target_dir" "$repo_dir"
	_deploy_security_advisories_files "$source_dir"
	_inject_plan_reminder "$target_dir"
	_migrate_mailbox_if_needed "$target_dir"
	_migrate_wavespeed_md "$target_dir"
	# Keep canonical workload tiers in deployed source. Runtime-specific agent
	# generation strips them from literal model fields and routing resolves the
	# available model and reasoning level at execution time.
	deploy_plugins "$target_dir" "$plugins_file"
	return 0
}

# _warn_deployed_script_drift source_dir target_dir
# Compares deployed scripts against canonical source and warns if any differ.
# This catches the case where someone edited ~/.aidevops/agents/scripts/ directly
# (those edits are overwritten by every deploy). Emits a warning listing drifted
# files and the canonical source path to edit instead.
# Non-fatal: always returns 0 so deployment proceeds.
#
# Performance: uses a single rsync --checksum --dry-run call instead of one
# diff -q subprocess per script (was 783 calls → now 1 call; t3221).
_warn_deployed_script_drift() {
	local source_dir="$1"
	local target_dir="$2"
	local source_scripts="$source_dir/scripts"
	local target_scripts="$target_dir/scripts"

	if [[ ! -d "$source_scripts" || ! -d "$target_scripts" ]]; then
		return 0
	fi

	local -a drifted=()
	if command -v rsync &>/dev/null; then
		# Single bulk comparison: rsync --checksum --dry-run reports changed files
		# without transferring anything. --out-format='%f' prints only the relative
		# path of each changed file. Filter to top-level *.sh only (no subdirs).
		local changed_file
		while IFS= read -r changed_file; do
			[[ -n "$changed_file" ]] || continue
			# Skip subdirectory scripts (only warn about top-level scripts/)
			[[ "$changed_file" == */* ]] && continue
			[[ "$changed_file" == *.sh ]] || continue
			drifted+=("$changed_file")
		done < <(rsync --checksum --dry-run \
			--out-format='%f' \
			--include='*.sh' --exclude='*/' --exclude='*' \
			"$source_scripts/" "$target_scripts/" 2>/dev/null || true)
	elif command -v diff &>/dev/null; then
		# Fallback: one diff -q per script (slow, only reached when rsync absent)
		local f bn
		for f in "$target_scripts"/*.sh; do
			[[ -f "$f" ]] || continue
			bn=$(basename "$f")
			local src="$source_scripts/$bn"
			if [[ -f "$src" ]] && ! diff -q "$src" "$f" &>/dev/null; then
				drifted+=("$bn")
			fi
		done
	fi

	if [[ ${#drifted[@]} -gt 0 ]]; then
		print_warning "Deployed scripts differ from canonical source (local edits will be overwritten; backup will be created):"
		for bn in "${drifted[@]}"; do
			print_warning "  $target_scripts/$bn"
			print_warning "    → canonical: $source_scripts/$bn"
		done
		print_warning "To keep personal scripts: use $target_dir/custom/scripts/"
		print_warning "To fix the canonical source: edit $source_scripts/ and re-run setup.sh"
	fi
	return 0
}

_validate_agent_source_dir() {
	local source_dir="$1"

	# Validate source directory exists (catches curl install from wrong directory)
	if [[ ! -d "$source_dir" ]]; then
		print_error "Agent source directory not found: $source_dir"
		print_info "This usually means setup.sh was run from the wrong directory."
		print_info "The bootstrap should have cloned the repo and re-executed."
		print_info ""
		print_info "To fix manually:"
		print_info "  cd ~/Git/aidevops && ./setup.sh"
		return 1
	fi

	return 0
}

_deploy_agent_plugin_namespaces=()

_collect_deploy_agent_plugin_namespaces() {
	local plugins_file="$1"

	_deploy_agent_plugin_namespaces=()
	if [[ -f "$plugins_file" ]] && command -v jq &>/dev/null; then
		local ns safe_ns
		while IFS= read -r ns; do
			if [[ -n "$ns" ]] && safe_ns=$(sanitize_plugin_namespace "$ns" 2>/dev/null); then
				if _is_reserved_agent_namespace "$safe_ns"; then
					print_warning "Skipping plugin namespace that collides with core agents directory: $safe_ns"
					continue
				fi
				_deploy_agent_plugin_namespaces+=("$safe_ns")
			fi
		done < <(jq -r '.plugins[].namespace // empty' "$plugins_file" 2>/dev/null)
	fi

	return 0
}

_prepare_agents_deploy_target() {
	local repo_dir="$1"
	local source_dir="$2"
	local target_dir="$3"

	# Warn if deployed scripts have been locally modified (GH#17414).
	# These edits will be overwritten — users must edit the canonical source.
	if [[ -d "$target_dir" ]]; then
		_warn_deployed_script_drift "$source_dir" "$target_dir"
	fi

	# Create backup if target exists (with rotation).
	# Skip when the deployed SHA matches the current HEAD (t3221) or when
	# target_dir is already a symlink into runtime-bundles/, which preserves
	# immutable rollback targets without duplicating 11k+ files into
	# agents-backups/ (GH#41862).
	if [[ -d "$target_dir" ]]; then
		local cur_sha dep_sha bundles_prefix resolved_target
		cur_sha=$(git -C "$repo_dir" rev-parse HEAD 2>/dev/null || echo "")
		dep_sha=$(cat "${HOME}/.aidevops/.deployed-sha" 2>/dev/null || echo "")
		bundles_prefix=""
		resolved_target=""
		if [[ -L "$target_dir" && -d "${target_dir%/*}/runtime-bundles" ]]; then
			bundles_prefix=$(cd "${target_dir%/*}/runtime-bundles" 2>/dev/null && pwd -P) || bundles_prefix=""
			if [[ -n "$bundles_prefix" ]]; then
				resolved_target=$(cd "$target_dir" 2>/dev/null && pwd -P) || resolved_target=""
			fi
		fi
		if [[ -n "$cur_sha" && -n "$dep_sha" && "$cur_sha" == "$dep_sha" ]]; then
			print_info "No changes since last deploy (${cur_sha:0:8}) — skipping backup"
		elif [[ -L "$target_dir" && -n "$bundles_prefix" && "$resolved_target" == "$bundles_prefix"/* ]]; then
			print_info "Runtime bundle already provides immutable rollback target — skipping redundant agents-backups copy"
		else
			create_backup_with_rotation "$target_dir" "agents"
		fi
	fi

	mkdir -p "$target_dir"
	return 0
}

_run_atomic_agents_deploy() {
	local source_dir="$1"
	local target_dir="$2"
	shift 2

	# Atomically copy source to staging, carry over user dirs, then swap.
	if [[ $# -gt 0 ]]; then
		_atomic_stage_and_deploy_agents "$source_dir" "$target_dir" "$@" || return 1
	else
		_atomic_stage_and_deploy_agents "$source_dir" "$target_dir" || return 1
	fi

	return 0
}

_verify_agents_deploy_or_restore() {
	local source_dir="$1"
	local target_dir="$2"
	local verify_rc=0
	aidevops_runtime_transition_lock_acquire || return 1
	# Never verify or roll back another invocation's successfully activated tree.
	if [[ -n "${_AIDEVOPS_ACTIVE_BUNDLE_ROOT:-}" &&
		"$(_runtime_bundle_resolve_root "$target_dir" 2>/dev/null || true)" != "$_AIDEVOPS_ACTIVE_BUNDLE_ROOT" ]]; then
		verify_rc=1
	else
		_verify_agents_deploy_or_restore_locked "$source_dir" "$target_dir" || verify_rc=$?
	fi
	aidevops_runtime_transition_lock_release
	return "$verify_rc"
}

_verify_agents_deploy_or_restore_locked() {
	local source_dir="$1"
	local target_dir="$2"
	local previous_root="${_AIDEVOPS_PREVIOUS_BUNDLE_ROOT:-}"

	# Postcondition: verify the swap actually produced a functional agents dir.
	# _atomic_stage_and_deploy_agents returns 0 on success, but this belt-and-
	# suspenders check catches future regressions where the function returns early
	# without correctly populating $target_dir (GH#22014/GH#21973). Restore
	# the stamp with the tree so auto-update does not suppress the next retry.
	if ! _verify_deployed_agents_tree "$target_dir"; then
		print_error "The agents directory was not correctly deployed — setup cannot continue"
		if [[ -L "$target_dir" && -d "$previous_root/scripts" ]]; then
			_runtime_bundle_switch_link "$target_dir" "$previous_root" || true
		else
			_restore_latest_agents_backup "$target_dir" || true
		fi
		_runtime_bundle_restore_stamp "$target_dir" || return 1
		return 1
	fi
	if ! _verify_deployed_core_plugin_freshness "$source_dir" "$target_dir"; then
		print_error "The agents directory contains stale core plugin files — setup cannot continue"
		if [[ -L "$target_dir" && -d "$previous_root/scripts" ]]; then
			_runtime_bundle_switch_link "$target_dir" "$previous_root" || true
		else
			_restore_latest_agents_backup "$target_dir" || true
		fi
		_runtime_bundle_restore_stamp "$target_dir" || return 1
		return 1
	fi

	return 0
}

_runtime_bundle_rollback() {
	local target_dir="$1"
	local rollback_rc=0
	aidevops_runtime_transition_lock_acquire || return 1
	_runtime_bundle_rollback_locked "$target_dir" || rollback_rc=$?
	aidevops_runtime_transition_lock_release
	return "$rollback_rc"
}

_runtime_bundle_rollback_locked() {
	local target_dir="$1"
	local previous_root="${_AIDEVOPS_PREVIOUS_BUNDLE_ROOT:-}"
	# An empty context or a different active root is not ours to roll back.
	[[ -n "${_AIDEVOPS_ACTIVE_BUNDLE_ROOT:-}" ]] || return 0
	[[ "$(_runtime_bundle_resolve_root "$target_dir" 2>/dev/null || true)" == "$_AIDEVOPS_ACTIVE_BUNDLE_ROOT" ]] || return 0
	if [[ -n "$previous_root" ]]; then
		[[ -d "$previous_root" ]] || return 1
		_runtime_bundle_switch_link "$target_dir" "$previous_root" || return 1
	else
		rm -f "$target_dir" || return 1
	fi
	_runtime_bundle_restore_stamp "$target_dir" || return 1
	return 0
}

_runtime_bundle_restore_stamp() {
	local target_dir="$1"
	if [[ -r "$target_dir/.bundle-manifest" ]]; then
		_runtime_bundle_write_active_sha "$target_dir" || return 1
	elif [[ -n "${_AIDEVOPS_PREVIOUS_DEPLOYED_SHA:-}" ]]; then
		_runtime_bundle_write_sha "$target_dir" "$_AIDEVOPS_PREVIOUS_DEPLOYED_SHA" || return 1
	else
		rm -f "${target_dir%/*}/.deployed-sha" || return 1
	fi
	return 0
}

_runtime_bundle_write_active_sha() {
	local target_dir="$1"
	local deployed_sha=""
	deployed_sha=$(_runtime_bundle_manifest_value "$target_dir/.bundle-manifest" git_sha) || return 1
	_runtime_bundle_write_sha "$target_dir" "$deployed_sha"
	return $?
}

_runtime_bundle_write_sha() {
	local target_dir="$1"
	local deployed_sha="$2"
	local stamp_file="${target_dir%/*}/.deployed-sha"
	local stamp_tmp="${stamp_file}.tmp.$$"
	# Archive installs have no Git metadata; preserve the manifest's explicit
	# unknown value. Release convergence still requires an exact commit SHA.
	[[ "$deployed_sha" =~ ^[0-9a-f]{40}$ || "$deployed_sha" == "$_AIDEVOPS_BUNDLE_UNKNOWN" ]] || return 1
	if ! printf '%s\n' "$deployed_sha" >"$stamp_tmp" || ! mv -f "$stamp_tmp" "$stamp_file"; then
		rm -f "$stamp_tmp"
		return 1
	fi
	return 0
}

_write_deployed_agents_sha() {
	local repo_dir="$1"
	local write_rc=0
	# Do not stamp the mutable source HEAD: another setup may have activated
	# a different bundle since this invocation staged its source tree.
	[[ -d "$repo_dir" ]] || return 1
	aidevops_runtime_transition_lock_acquire || return 1
	_runtime_bundle_write_active_sha "${HOME}/.aidevops/agents" || write_rc=$?
	aidevops_runtime_transition_lock_release
	return "$write_rc"
}

_sync_agent_bin_shims() {
	local target_dir="$1"
	local user_bin_dir="${HOME}/.aidevops/bin"
	local shim=""
	local shim_name=""
	local existing=""
	local existing_target=""

	[[ -n "$target_dir" ]] || return 1
	mkdir -p "$user_bin_dir" || return 1

	for existing in "$user_bin_dir"/*; do
		[[ -L "$existing" ]] || continue
		existing_target=$(readlink "$existing" 2>/dev/null || true)
		case "$existing_target" in
		"${target_dir}/bin/"*)
			[[ -e "$existing_target" ]] || rm -f "$existing"
			;;
		esac
	done

	if [[ -d "${target_dir}/bin" ]]; then
		for shim in "${target_dir}/bin/"*; do
			[[ -f "$shim" ]] || continue
			shim_name=$(basename "$shim")
			# These names are owned by the launchd installers. Replacing them
			# with routine wrappers makes setup and scheduler enablement alternate
			# the targets, which triggers repeat macOS background-item notices.
			case "$shim_name" in
			aidevops-auto-update | aidevops-repo-sync) continue ;;
			esac
			ln -sfn "$shim" "${user_bin_dir}/${shim_name}" || return 1
		done
	fi
	return 0
}

_install_canonical_git_guard_shim() {
	local target_dir="$1"
	local guard_shim="${target_dir}/scripts/git"
	[[ -x "$guard_shim" ]] || {
		print_error "Canonical Git guard shim is missing or not executable: $guard_shim"
		return 1
	}
	mkdir -p "$HOME/.aidevops/bin" || return 1
	ln -sfn "$guard_shim" "$HOME/.aidevops/bin/git" || return 1
	return 0
}

# Returns 0 when pid $1 is the current shell or one of its ancestors.
_process_is_self_or_ancestor() {
	local target_pid="$1"
	local current_pid="$$"
	local depth=0
	while [[ "$current_pid" =~ ^[0-9]+$ ]] && [[ "$current_pid" -gt 1 ]] && [[ "$depth" -lt 64 ]]; do
		[[ "$current_pid" == "$target_pid" ]] && return 0
		current_pid=$(ps -o ppid= -p "$current_pid" 2>/dev/null | tr -d '[:space:]')
		depth=$((depth + 1))
	done
	return 1
}

# Count live busy sessions + background jobs reported by V2 service heartbeats
# (GH#35902, GH#43690). Fail-closed: returns 1 and prints "unknown" when the
# activity directory or matching fresh heartbeat is missing, stale (>900s),
# symlinked, or unreadable — never prints 0 on unknown state.
_opencode_v2_busy_sessions_count() {
	local service_pid="$1"
	if _agent_deploy_load_v2_upgrade_lib && declare -F _opencode_v2_upgrade_busy_sessions >/dev/null 2>&1; then
		_opencode_v2_upgrade_busy_sessions "$service_pid"
		return $?
	fi
	printf 'unknown\n'
	return 1
}

# Count live non-service client PIDs with ESTABLISHED TCP connections to the V2
# background service port (GH#35902). Deferring automatic restarts while TUI
# tabs are connected prevents ECONNRESET disconnects and stale-socket model
# switch errors on the next interactive prompt.
_opencode_v2_connected_clients_count() {
	local service_pid="$1"
	local service_file="$2"
	local service_url="" service_port="" count=0
	service_url=$(jq -r '.url // empty' "$service_file" 2>/dev/null) || service_url=""
	if [[ "$service_url" =~ :([0-9]+)(/|$) ]]; then
		service_port="${BASH_REMATCH[1]}"
	fi
	if [[ -z "$service_port" ]]; then
		printf '0\n'
		return 0
	fi
	if command -v lsof >/dev/null 2>&1; then
		count=$(lsof -nP -iTCP:"$service_port" -sTCP:ESTABLISHED -F p 2>/dev/null |
			awk -v svc="p${service_pid}" '/^p[0-9]+$/ && $0 != svc && !seen[$0]++ { c++ } END { print c + 0 }') || count=0
	elif command -v ss >/dev/null 2>&1; then
		count=$(ss -Htn state established "( sport = :${service_port} )" 2>/dev/null |
			awk 'NF > 0 { c++ } END { print c + 0 }') || count=0
	fi
	[[ "$count" =~ ^[0-9]+$ ]] || count=0
	printf '%s\n' "$count"
	return 0
}

# OpenCode V2 runs a long-lived background service. After the runtime bundle
# swaps underneath it, locations that service opens for the first time stop
# loading the aidevops plugin, so provider OAuth hooks are absent and requests
# fail with "API key is invalid". Restart immediately when idle with no clients
# attached. If any V2 session is busy, defer with a warning and persist a
# deferral marker. If clients are connected, coalesce restarts behind the
# bundle-restart grace window (AIDEVOPS_OPENCODE_V2_BUNDLE_RESTART_IDLE_GRACE_SECONDS,
# default 4h; 0 disables automatic connected-client restarts) and require quiet
# heartbeats (AIDEVOPS_OPENCODE_V2_BUNDLE_RESTART_IDLE_QUIET_SECONDS, default
# 15m) plus an empty /api/session/active probe before restarting (GH#43392,
# GH#43459; override with AIDEVOPS_FORCE_OPENCODE_V2_SERVICE_RESTART=1).
# Restart through the managed opencode2 shim: it drops the caller's session and
# headless environment so the restarted service stays interactive (GH#32498).
_agent_deploy_load_v2_upgrade_lib() {
	declare -F opencode_v2_bundle_record_deferral >/dev/null 2>&1 && return 0
	local lib_path=""
	local mod_dir="${BASH_SOURCE[0]%/*}"
	for lib_path in \
		"${mod_dir}/../../opencode-v2-runtime-upgrade-lib.sh" \
		"${HOME}/.aidevops/agents/scripts/opencode-v2-runtime-upgrade-lib.sh"; do
		if [[ -f "$lib_path" ]]; then
			# shellcheck source=../../opencode-v2-runtime-upgrade-lib.sh
			# shellcheck disable=SC1091
			source "$lib_path" && return 0
		fi
	done
	return 1
}

_opencode_v2_deploy_restart_gate() {
	local service_pid="$1" service_file="$2" state_home="$3" has_deferral_lib="$4"
	if [[ "$has_deferral_lib" -eq 0 ]] || ! _opencode_v2_load_restart_safety_lib; then
		((has_deferral_lib)) && opencode_v2_bundle_record_deferral "$service_pid" "restart_safety_lib_missing" 0 0 "$state_home"
		print_warning "Restart safety helper unavailable; deferring OpenCode V2 service restart — run 'opencode2 service restart' when idle (or set AIDEVOPS_FORCE_OPENCODE_V2_SERVICE_RESTART=1)"
		return 1
	fi
	local hold_rc=0
	restart_safety_has_active_hold || hold_rc=$?
	if ((hold_rc != 0)); then
		local hold_reason_code="restart_hold"
		((hold_rc == 2)) && hold_reason_code="restart_hold_unverifiable"
		opencode_v2_bundle_record_deferral "$service_pid" "$hold_reason_code" 0 0 "$state_home"
		print_warning "Active restart hold (${RESTART_SAFETY_HOLD_REASON}); deferring OpenCode V2 service restart — run 'opencode2 service restart' when idle (or set AIDEVOPS_FORCE_OPENCODE_V2_SERVICE_RESTART=1)"
		return 1
	fi
	local now_epoch="" hb_rc=0 connected_clients=0
	now_epoch=$(_opencode_v2_upgrade_now_epoch)
	restart_safety_heartbeat_inspect "$service_pid" "$now_epoch" 900 0 || hb_rc=$?
	if ((hb_rc == 2)); then
		opencode_v2_bundle_record_deferral "$service_pid" "heartbeat_unknown" 0 0 "$state_home"
		print_warning "OpenCode V2 service heartbeat is unknown (${RESTART_SAFETY_HB_REASON}); deferring restart — run 'opencode2 service restart' when idle (or set AIDEVOPS_FORCE_OPENCODE_V2_SERVICE_RESTART=1)"
		return 1
	fi
	if ((hb_rc == 1)); then
		if ((RESTART_SAFETY_HB_BUSY > 0)); then
			opencode_v2_bundle_record_deferral "$service_pid" "busy_sessions" 0 "$RESTART_SAFETY_HB_BUSY" "$state_home"
			print_warning "OpenCode V2 service has ${RESTART_SAFETY_HB_BUSY} busy session(s); deferring restart — run 'opencode2 service restart' when idle (or set AIDEVOPS_FORCE_OPENCODE_V2_SERVICE_RESTART=1)"
			return 1
		fi
		opencode_v2_bundle_record_deferral "$service_pid" "background_jobs" 0 "$RESTART_SAFETY_HB_BG_JOBS" "$state_home"
		print_warning "OpenCode V2 service has ${RESTART_SAFETY_HB_BG_JOBS} background job(s); deferring restart — run 'opencode2 service restart' when idle (or set AIDEVOPS_FORCE_OPENCODE_V2_SERVICE_RESTART=1)"
		return 1
	fi
	local bg_procs=""
	if ! bg_procs=$(restart_safety_pid_background_jobs "$service_pid" "${state_home}/opencode/pty"); then
		opencode_v2_bundle_record_deferral "$service_pid" "process_scan_unknown" 0 0 "$state_home"
		print_warning "Cannot inspect OpenCode V2 service descendant processes; deferring restart — run 'opencode2 service restart' when idle (or set AIDEVOPS_FORCE_OPENCODE_V2_SERVICE_RESTART=1)"
		return 1
	fi
	if [[ -n "${bg_procs//[[:space:]]/}" ]]; then
		opencode_v2_bundle_record_deferral "$service_pid" "background_jobs" 0 1 "$state_home"
		print_warning "OpenCode V2 service has live background shell/PTY process(es); deferring restart — run 'opencode2 service restart' when idle (or set AIDEVOPS_FORCE_OPENCODE_V2_SERVICE_RESTART=1)"
		return 1
	fi
	connected_clients=$(_opencode_v2_connected_clients_count "$service_pid" "$service_file")
	if [[ "$connected_clients" =~ ^[0-9]+$ ]] && ((connected_clients > 0)); then
		if ! opencode_v2_bundle_verify_idle_for_restart "$service_pid" "$service_file" "$state_home"; then
			opencode_v2_bundle_record_deferral "$service_pid" "connected_clients" "$connected_clients" 0 "$state_home"
			print_warning "OpenCode V2 service has ${connected_clients} connected client(s); deferring restart — run 'opencode2 service restart' when idle (or set AIDEVOPS_FORCE_OPENCODE_V2_SERVICE_RESTART=1)"
			return 1
		fi
	elif ! _opencode_v2_upgrade_verify_idle_service "$service_pid" "$service_file" "$now_epoch" 0; then
		opencode_v2_bundle_record_deferral "$service_pid" "activity_unverified" 0 0 "$state_home"
		print_warning "OpenCode V2 service activity is busy or unverified; deferring restart — run 'opencode2 service restart' when idle (or set AIDEVOPS_FORCE_OPENCODE_V2_SERVICE_RESTART=1)"
		return 1
	fi
	return 0
}

_restart_opencode_v2_service_after_deploy() {
	[[ "${AIDEVOPS_SKIP_OPENCODE_V2_SERVICE_RESTART:-0}" == "1" ]] && return 0
	local v2_root="${AIDEVOPS_OPENCODE_V2_ROOT:-${HOME}/.aidevops/runtimes/opencode-v2}"
	local state_home="${AIDEVOPS_OPENCODE_V2_STATE_HOME:-${v2_root}/state}"
	local service_file="${state_home}/opencode/service.json"
	local has_deferral_lib=0
	_agent_deploy_load_v2_upgrade_lib && has_deferral_lib=1
	if [[ ! -f "$service_file" ]] || ! command -v jq >/dev/null 2>&1; then
		((has_deferral_lib)) && opencode_v2_bundle_clear_deferral "$state_home"
		return 0
	fi

	local service_pid=""
	service_pid=$(jq -r '.pid // empty' "$service_file" 2>/dev/null) || service_pid=""
	if [[ ! "$service_pid" =~ ^[0-9]+$ ]] || ! kill -0 "$service_pid" 2>/dev/null; then
		((has_deferral_lib)) && opencode_v2_bundle_clear_deferral "$state_home"
		return 0
	fi

	# Never kill the service hosting the session that is running this setup.
	if _process_is_self_or_ancestor "$service_pid"; then
		((has_deferral_lib)) && opencode_v2_bundle_record_deferral "$service_pid" "self_hosted" 1 0 "$state_home"
		print_warning "OpenCode V2 service hosts this session; run 'opencode2 service restart' afterwards to load the new aidevops bundle"
		return 0
	fi

	if [[ "${AIDEVOPS_FORCE_OPENCODE_V2_SERVICE_RESTART:-0}" != "1" ]]; then
		_opencode_v2_deploy_restart_gate "$service_pid" "$service_file" "$state_home" "$has_deferral_lib" || return 0
	fi

	local v2_bin=""
	local resolved_file="$HOME/.aidevops/.opencode-v2-bin-resolved"
	[[ -f "$resolved_file" ]] && v2_bin=$(<"$resolved_file")
	[[ -n "$v2_bin" && -x "$v2_bin" ]] || v2_bin="$HOME/.local/bin/opencode2"
	if [[ ! -x "$v2_bin" ]]; then
		((has_deferral_lib)) && opencode_v2_bundle_record_deferral "$service_pid" "binary_missing" 0 0 "$state_home"
		print_warning "OpenCode V2 service is running but opencode2 was not found; run 'opencode2 service restart' to load the new aidevops bundle"
		return 0
	fi

	if declare -F opencode_v2_restart_capture_snapshot >/dev/null 2>&1; then
		opencode_v2_restart_capture_snapshot "$service_pid" "agent_deploy" "$state_home" >/dev/null
	fi
	local restart_rc=0 health_rc=0
	if declare -F _opencode_v2_upgrade_service_cmd >/dev/null 2>&1; then
		_opencode_v2_upgrade_service_cmd "$v2_bin" restart || restart_rc=$?
	elif declare -F timeout_sec >/dev/null 2>&1; then
		timeout_sec 60 "$v2_bin" service restart >/dev/null 2>&1 || restart_rc=$?
	else
		"$v2_bin" service restart >/dev/null 2>&1 || restart_rc=$?
	fi
	if declare -F opencode_v2_restart_verify_health >/dev/null 2>&1; then
		opencode_v2_restart_verify_health "$state_home" "$restart_rc" "agent_deploy" || health_rc=$?
	else
		health_rc="$restart_rc"
	fi
	if [[ "$restart_rc" -eq 0 && "$health_rc" -eq 0 ]]; then
		((has_deferral_lib)) && opencode_v2_bundle_clear_deferral "$state_home"
		print_success "Restarted OpenCode V2 background service to load the new aidevops bundle"
	else
		((has_deferral_lib)) && opencode_v2_bundle_record_deferral "$service_pid" "restart_failed" 0 0 "$state_home"
		print_warning "OpenCode V2 service restart failed (exit $restart_rc, health $health_rc); run 'opencode2 service restart' manually"
	fi
	return 0
}

# _deploy_stable_buzz_plugin source_dir [dest_dir]
# Buzz saves the folder it was added from and watches it for changes. The
# ~/.aidevops/agents symlink resolves into a versioned runtime bundle, so Buzz
# would watch a frozen bundle. Mirror the plugin into a real, non-versioned
# folder, replacing each file with an atomic same-directory rename.
_deploy_stable_buzz_plugin() {
	local source_dir="$1"
	local dest_dir="${2:-$HOME/.aidevops/plugins/buzz-aidevops}"
	local plugin_src="$source_dir/plugins/buzz-aidevops"
	local src_file="" name="" tmp_file="" existing=""

	[[ -d "$plugin_src" ]] || return 0
	# A symlinked destination would resolve back into a versioned bundle.
	if [[ -L "$dest_dir" ]]; then
		rm -f "$dest_dir" || return 1
	fi
	mkdir -p "$dest_dir" || return 1

	for src_file in "$plugin_src"/*; do
		[[ -f "$src_file" && ! -L "$src_file" ]] || continue
		name="${src_file##*/}"
		if [[ -f "$dest_dir/$name" && ! -L "$dest_dir/$name" ]] && cmp -s "$src_file" "$dest_dir/$name"; then
			continue
		fi
		tmp_file=$(mktemp "$dest_dir/.${name}.XXXXXX") || return 1
		if ! cp "$src_file" "$tmp_file" || ! chmod 644 "$tmp_file" || ! mv -f "$tmp_file" "$dest_dir/$name"; then
			rm -f "$tmp_file"
			return 1
		fi
	done

	# Remove files no longer shipped by the plugin.
	for existing in "$dest_dir"/*; do
		[[ -e "$existing" || -L "$existing" ]] || continue
		name="${existing##*/}"
		if [[ ! -f "$plugin_src/$name" || -L "$plugin_src/$name" ]]; then
			rm -rf "$existing" || return 1
		fi
	done
	return 0
}

_write_stable_plugin_file_atomic() {
	local dest_file="$1"
	local content="$2"
	local dest_dir="${dest_file%/*}"
	local name="${dest_file##*/}"
	local tmp_file=""

	# The host watches these directories, not just the final filenames.
	# Even creating and removing a temporary file can wake a live location.
	if [[ -f "$dest_file" && ! -L "$dest_file" ]] && printf '%s' "$content" | cmp -s - "$dest_file"; then
		return 0
	fi
	tmp_file=$(mktemp "$dest_dir/.${name}.XXXXXX") || return 1
	if ! printf '%s' "$content" >"$tmp_file"; then
		rm -f "$tmp_file"
		return 1
	fi
	if ! chmod 644 "$tmp_file" || ! mv -f "$tmp_file" "$dest_file"; then
		rm -f "$tmp_file"
		return 1
	fi
	return 0
}

_migrate_opencode_v2_config_to_stable_plugin() {
	local dest_dir="$1"
	local legacy_url="file://${HOME}/.aidevops/agents/plugins/opencode-aidevops/v2-plugin"
	local stable_url="file://${dest_dir}"
	local v2_root="${AIDEVOPS_OPENCODE_V2_ROOT:-${HOME}/.aidevops/runtimes/opencode-v2}"
	local v2_cfg_home="${AIDEVOPS_OPENCODE_V2_CONFIG_HOME:-${v2_root}/config}"
	local v2_cfg_dir="${AIDEVOPS_OPENCODE_V2_CONFIG_DIR:-${v2_cfg_home}/opencode}"
	local v2_cfg="${AIDEVOPS_OPENCODE_V2_CONFIG:-${v2_cfg_dir}/opencode.json}"
	local global_cfg="${HOME}/.config/opencode/opencode.json"
	local cfg="" tmp_cfg=""

	command -v jq >/dev/null 2>&1 || return 0
	for cfg in "$v2_cfg" "$global_cfg"; do
		[[ -f "$cfg" ]] || continue
		if ! jq -e --arg legacy "$legacy_url" \
			'(.plugins // []) | any(. == $legacy)' "$cfg" >/dev/null 2>&1; then
			continue
		fi
		tmp_cfg=$(mktemp "${cfg%/*}/.opencode.json.XXXXXX") || continue
		if jq --arg legacy "$legacy_url" --arg stable "$stable_url" \
			'.plugins = ((.plugins // []) | map(if . == $legacy then $stable else . end) | unique)' \
			"$cfg" >"$tmp_cfg" 2>/dev/null; then
			mv -f "$tmp_cfg" "$cfg" || rm -f "$tmp_cfg"
		else
			rm -f "$tmp_cfg"
		fi
	done
	return 0
}

# Desktop requires real files inside the package. Publish the descriptor last;
# enabling the GUI remains a separate, hash-bound approval.
_deploy_stable_opencode_gui() {
	local gui="$1"
	local dest="$2"
	local asset="" relative=""
	[[ -f "$gui/plugin.toml" ]] || return 0
	[[ ! -L "$gui" && ! -L "$dest" ]] || return 1
	mkdir -p "$dest" || return 1
	[[ ! -L "$gui/icons" && ! -L "$dest/icons" ]] || return 1
	if [[ -d "$gui/icons" ]]; then
		mkdir -p "$dest/icons" || return 1
	fi
	for asset in "$gui"/*.js "$gui"/icons/*.svg "$gui/plugin.toml"; do
		[[ "$asset" == "$gui/icons/*.svg" && ! -e "$asset" ]] && continue
		relative="${asset#"$gui"/}"
		[[ -f "$asset" && ! -L "$asset" && ! -d "$dest/$relative" ]] || return 1
		_write_stable_plugin_file_atomic "$dest/$relative" "$(<"$asset")"$'\n' || return 1
	done
	return 0
}

# _deploy_stable_opencode_v2_plugin agents_dir [dest_dir]
# OpenCode V2 validates local plugin directories via ConfigPluginSource.scan:
# realpath(dir) must contain realpath(Bun.resolveSync(entry, dir)). Because
# ~/.aidevops/agents is a symlink to a versioned runtime bundle and Bun caches
# Bun.resolveSync targets in-process, swapping ~/.aidevops/agents while
# `opencode2 serve --service` stays alive causes V2 to silently drop the plugin
# on new locations and reloads. Keep a real, non-symlinked wrapper directory at
# ~/.aidevops/plugins/opencode-aidevops/v2-plugin whose re-exports point at the
# active bundle's resolved realpath, updated atomically on deploy.
_deploy_stable_opencode_v2_plugin() {
	local agents_dir="$1"
	local dest_dir="${2:-$HOME/.aidevops/plugins/opencode-aidevops/v2-plugin}"
	local plugin_src="$agents_dir/plugins/opencode-aidevops"
	local plugin_src_real="" parent_dir="" escaped_root=""
	local pkg_json="" index_js="" tui_js=""

	[[ -d "$plugin_src" ]] || return 0
	plugin_src_real=$(cd -P "$plugin_src" 2>/dev/null && pwd -P) || return 0
	[[ -f "$plugin_src_real/v2.mjs" ]] || return 0

	parent_dir="${dest_dir%/*}"
	if [[ -L "$parent_dir" ]]; then
		rm -f "$parent_dir" || return 1
	fi
	if [[ -L "$dest_dir" ]]; then
		rm -f "$dest_dir" || return 1
	fi
	mkdir -p "$dest_dir" || return 1

	escaped_root="${plugin_src_real//\\/\\\\}"
	escaped_root="${escaped_root//\"/\\\"}"

	if [[ -f "$plugin_src_real/v2-plugin/package.json" ]]; then
		pkg_json="$(<"$plugin_src_real/v2-plugin/package.json")"$'\n'
	else
		pkg_json=$'{\n  "type": "module",\n  "main": "./index.mjs",\n  "exports": "./index.mjs"\n}\n'
	fi
	_deploy_stable_opencode_gui "$plugin_src_real/v2-plugin/gui" "$dest_dir/gui" || return 1
	_write_stable_plugin_file_atomic "$dest_dir/package.json" "$pkg_json" || return 1

	index_js=$(printf '%s\n' \
		"// SPDX-License-Identifier: MIT" \
		"// Managed by aidevops setup.sh — stable non-symlink wrapper for OpenCode V2." \
		"// Targets the active bundle realpath so Bun.resolveSync never drops the plugin across bundle swaps." \
		"export { default } from \"${escaped_root}/v2.mjs\";" \
		"export * from \"${escaped_root}/v2.mjs\";")$'\n'
	_write_stable_plugin_file_atomic "$dest_dir/index.mjs" "$index_js" || return 1

	if [[ -f "$plugin_src_real/v2-plugin/tui.mjs" ]]; then
		tui_js=$(printf '%s\n' \
			"// SPDX-License-Identifier: MIT" \
			"// Managed by aidevops setup.sh — stable non-symlink TUI wrapper for OpenCode V2." \
			"export { default } from \"${escaped_root}/v2-plugin/tui.mjs\";" \
			"export * from \"${escaped_root}/v2-plugin/tui.mjs\";")$'\n'
		_write_stable_plugin_file_atomic "$dest_dir/tui.mjs" "$tui_js" || return 1
	else
		rm -f "$dest_dir/tui.mjs"
	fi

	if [[ "$dest_dir" == "$HOME/.aidevops/plugins/opencode-aidevops/v2-plugin" ]]; then
		_migrate_opencode_v2_config_to_stable_plugin "$dest_dir"
	fi
	return 0
}

# GH#42862: keep <v2-config>/opencode/AGENTS.md as a regular non-symlink file
# updated only when AGENTS.md content changes, matching _deploy_stable_opencode_v2_plugin
# so bundle swaps never change its resolved path in live OpenCode V2 sessions.
_deploy_stable_opencode_v2_framework_guide() {
	local agents_dir="$1"
	local v2_root="${AIDEVOPS_OPENCODE_V2_ROOT:-${HOME}/.aidevops/runtimes/opencode-v2}"
	local v2_cfg_home="${AIDEVOPS_OPENCODE_V2_CONFIG_HOME:-${v2_root}/config}"
	local v2_cfg_dir="${2:-${AIDEVOPS_OPENCODE_V2_CONFIG_DIR:-${v2_cfg_home}/opencode}}"
	local guide_src="$agents_dir/AGENTS.md"
	local guide_dst="$v2_cfg_dir/AGENTS.md"
	local hash_file="$v2_cfg_dir/.AGENTS.md.aidevops-sha256"
	local current_target="" src_sha="" dst_sha="" recorded_sha="" tmp_file="" tmp_hash=""

	[[ -f "$guide_src" && -d "$v2_cfg_dir" ]] || return 0
	if declare -F _setup_opencode_v2_link_framework_guide >/dev/null 2>&1; then
		_setup_opencode_v2_link_framework_guide "$v2_cfg_dir" "$guide_src"
		return $?
	fi
	if command -v shasum >/dev/null 2>&1; then
		src_sha=$(shasum -a 256 "$guide_src" 2>/dev/null | awk '{print $1}') || src_sha=""
	elif command -v sha256sum >/dev/null 2>&1; then
		src_sha=$(sha256sum "$guide_src" 2>/dev/null | awk '{print $1}') || src_sha=""
	fi
	if [[ -L "$guide_dst" ]]; then
		current_target=$(readlink "$guide_dst" 2>/dev/null || true)
		[[ "$current_target" == "$HOME/.aidevops/"* ]] || return 0
	elif [[ -e "$guide_dst" ]]; then
		[[ -f "$guide_dst" ]] || return 0
		if cmp -s "$guide_src" "$guide_dst"; then
			return 0
		fi
		if [[ -f "$hash_file" && ! -L "$hash_file" ]]; then
			IFS= read -r recorded_sha <"$hash_file" || recorded_sha=""
		fi
		if command -v shasum >/dev/null 2>&1; then
			dst_sha=$(shasum -a 256 "$guide_dst" 2>/dev/null | awk '{print $1}') || dst_sha=""
		elif command -v sha256sum >/dev/null 2>&1; then
			dst_sha=$(sha256sum "$guide_dst" 2>/dev/null | awk '{print $1}') || dst_sha=""
		fi
		[[ -n "$recorded_sha" && -n "$dst_sha" && "$dst_sha" == "$recorded_sha" ]] || return 0
	fi
	tmp_file=$(mktemp "$v2_cfg_dir/.AGENTS.md.XXXXXX") || return 1
	if ! cp "$guide_src" "$tmp_file" || ! chmod 644 "$tmp_file" || ! mv -f "$tmp_file" "$guide_dst"; then
		rm -f "$tmp_file"
		return 1
	fi
	if [[ -n "$src_sha" ]]; then
		tmp_hash=$(mktemp "$v2_cfg_dir/.AGENTS.md.sha256.XXXXXX") || return 0
		if printf '%s\n' "$src_sha" >"$tmp_hash" && chmod 644 "$tmp_hash" && mv -f "$tmp_hash" "$hash_file"; then
			:
		else
			rm -f "$tmp_hash"
		fi
	fi
	return 0
}

# GH#41057: carry private primary-agent root links (<name>.md -> custom/... or
# draft/...) from the active tree into the staged bundle so activation is atomic
# for existing agents. New/renamed agents are still added by the post-activation
# sync. Never overrides a file the staged bundle ships.
_carry_forward_private_agent_links() {
	local active_dir="$1"
	local staged_dir="$2"
	local link="" name="" dest="" resolved=""

	[[ -d "$active_dir" && -d "$staged_dir" ]] || return 0
	for link in "$active_dir"/*.md; do
		[[ -L "$link" ]] || continue
		name="${link##*/}"
		dest="$staged_dir/$name"
		[[ -e "$dest" || -L "$dest" ]] && continue
		resolved=$(readlink "$link") || continue
		case "$resolved" in
		*/custom/* | */draft/* | custom/* | draft/*) ;;
		*) continue ;;
		esac
		[[ -e "$link" ]] || continue
		ln -s "$resolved" "$dest" || return 1
	done
	return 0
}

# Keep module-only callers working without setup.sh's timing infrastructure.
# Execute in this shell: staging and activation publish state for later steps.
_time_agent_deploy_step() {
	local step="$1"
	shift
	local step_rc=0
	if declare -F _time_step >/dev/null 2>&1; then
		_time_step "deploy_aidevops_agents/$step" "$step" "$@" || step_rc=$?
	else
		"$step" "$@" || step_rc=$?
	fi
	return "$step_rc"
}

deploy_aidevops_agents() {
	print_info "Deploying aidevops agents to ~/.aidevops/agents/..."

	# Use INSTALL_DIR (set by setup.sh) — BASH_SOURCE[0] points to .agents/scripts/setup/modules/
	# which is not the repo root, so we can't derive .agents/ from it
	local repo_dir="${INSTALL_DIR:?INSTALL_DIR must be set by setup.sh}"
	local source_dir="$repo_dir/.agents"
	local target_dir="$HOME/.aidevops/agents"
	local plugins_file="$HOME/.config/aidevops/plugins.json"

	_time_agent_deploy_step _validate_agent_source_dir "$source_dir" || return 1
	_time_agent_deploy_step _collect_deploy_agent_plugin_namespaces "$plugins_file" || return 1
	if _time_agent_deploy_step _runtime_bundle_active_matches_clean_source "$repo_dir" "$source_dir" "$target_dir" "$plugins_file"; then
		print_info "Active runtime bundle already matches clean source commit; skipping bundle restage"
	else
		_time_agent_deploy_step _prepare_agents_deploy_target "$repo_dir" "$source_dir" "$target_dir" || return 1
		# Bash 3.2 with nounset treats an empty array expansion as unbound. Avoid
		# expanding it when no plugin namespaces are configured.
		if [[ ${#_deploy_agent_plugin_namespaces[@]} -gt 0 ]]; then
			_time_agent_deploy_step _runtime_bundle_stage "$repo_dir" "$source_dir" "$target_dir" "$plugins_file" \
				"${_deploy_agent_plugin_namespaces[@]}" || return $?
		else
			_time_agent_deploy_step _runtime_bundle_stage "$repo_dir" "$source_dir" "$target_dir" "$plugins_file" || return $?
		fi
		_time_agent_deploy_step _carry_forward_private_agent_links "$target_dir" "$_AIDEVOPS_STAGED_BUNDLE_DIR/agents" || return 1
		_time_agent_deploy_step _runtime_bundle_activate "$target_dir" "$_AIDEVOPS_STAGED_BUNDLE_DIR" || return $?
		_time_agent_deploy_step _verify_agents_deploy_or_restore "$source_dir" "$target_dir" || return 1
	fi
	_time_agent_deploy_step pin_aidevops_active_runtime_bundle_root || {
		print_error "Unable to bind setup to the activated runtime bundle"
		return 1
	}

	local deploy_refusal_advisory="${AIDEVOPS_ADVISORIES_DIR:-${target_dir%/*}/advisories}/deploy-refused.advisory"
	if [[ -f "$deploy_refusal_advisory" && ! -L "$deploy_refusal_advisory" ]]; then
		rm -f "$deploy_refusal_advisory" 2>/dev/null || true
	fi

	print_success "Deployed agents to $target_dir"
	_time_agent_deploy_step _deploy_stable_buzz_plugin "$source_dir" ||
		print_warning "Failed to update stable Buzz plugin folder (~/.aidevops/plugins/buzz-aidevops)"
	_time_agent_deploy_step _deploy_stable_opencode_v2_plugin "$target_dir" ||
		print_warning "Failed to update stable OpenCode V2 plugin wrapper (~/.aidevops/plugins/opencode-aidevops/v2-plugin)"
	_time_agent_deploy_step _deploy_stable_opencode_v2_framework_guide "$target_dir" ||
		print_warning "Failed to update stable OpenCode V2 framework guide (AGENTS.md)"
	_time_agent_deploy_step _install_canonical_git_guard_shim "$target_dir" || return 1
	_time_agent_deploy_step _sync_agent_bin_shims "$target_dir" || return 1

	_time_agent_deploy_step _write_deployed_agents_sha "$repo_dir"
	_time_agent_deploy_step _restart_opencode_v2_service_after_deploy

	return 0
}

inject_agents_reference() {
	print_info "Adding aidevops reference to AI assistant configurations..."

	# Delegate to prompt-injection-adapter.sh (t1665.3) which handles all runtimes.
	# The adapter deploys AGENTS.md references via each runtime's native mechanism:
	# OpenCode (json-instructions), Claude (AGENTS.md autodiscovery), Codex, Cursor,
	# Droid, Gemini, Windsurf, Continue, Kilo, Kiro, Aider.
	local adapter_script="${INSTALL_DIR}/.agents/scripts/prompt-injection-adapter.sh"

	if [[ -f "$adapter_script" ]]; then
		# shellcheck source=/dev/null
		source "$adapter_script"
		deploy_prompts_for_all_runtimes
	else
		# Fallback: adapter not yet deployed — use legacy inline logic
		# This path is only hit during initial setup before .agents/ is deployed.
		print_warning "prompt-injection-adapter.sh not found — using legacy deployment"
		_inject_agents_reference_legacy
	fi

	return 0
}

# Legacy fallback for inject_agents_reference — used only when the adapter
# script is not yet available (e.g., during initial setup before .agents/ deploy).
# Will be removed once t1665 migration is complete.
_inject_agents_reference_legacy() {
	local reference_line="$_AIDEVOPS_REFERENCE_LINE"

	# AI assistant agent directories - these receive AGENTS.md reference
	local ai_agent_dirs=(
		"$HOME/.claude:commands"
		"$HOME/.opencode:."
	)

	local updated_count=0

	for entry in "${ai_agent_dirs[@]}"; do
		local config_dir="${entry%%:*}"
		local agents_subdir="${entry##*:}"
		local agents_dir="$config_dir/$agents_subdir"
		local agents_file="$agents_dir/AGENTS.md"

		# Only process if the config directory exists (tool is installed)
		if [[ -d "$config_dir" ]]; then
			mkdir -p "$agents_dir"

			if [[ -f "$agents_file" ]]; then
				local first_line
				first_line=$(head -1 "$agents_file" 2>/dev/null || echo "")
				if [[ "$first_line" != *"aidevops/agents/AGENTS.md"* ]]; then
					local temp_file
					temp_file=$(mktemp)
					trap 'rm -f "${temp_file:-}"' RETURN
					echo "$reference_line" >"$temp_file"
					echo "" >>"$temp_file"
					cat "$agents_file" >>"$temp_file"
					mv "$temp_file" "$agents_file"
					print_success "Added reference to $agents_file"
					((++updated_count))
				else
					print_info "Reference already exists in $agents_file"
				fi
			else
				echo "$reference_line" >"$agents_file"
				print_success "Created $agents_file with aidevops reference"
				((++updated_count))
			fi
		fi
	done

	if [[ $updated_count -eq 0 ]]; then
		print_info "No AI assistant configs found to update (tools may not be installed yet)"
	else
		print_success "Updated $updated_count AI assistant configuration(s)"
	fi

	# Clean up stale AGENTS.md from OpenCode agent dir
	rm -f "$HOME/.config/opencode/agent/AGENTS.md"

	# Deploy OpenCode config-level AGENTS.md from managed template
	local opencode_config_dir="$HOME/.config/opencode"
	local opencode_config_agents="$opencode_config_dir/AGENTS.md"
	local template_source="$INSTALL_DIR/templates/opencode-config-agents.md"

	if [[ -d "$opencode_config_dir" && -f "$template_source" ]]; then
		if [[ -f "$opencode_config_agents" ]]; then
			if ! diff -q "$template_source" "$opencode_config_agents" &>/dev/null; then
				create_backup_with_rotation "$opencode_config_agents" "opencode-agents"
			fi
		fi
		if cp "$template_source" "$opencode_config_agents"; then
			print_success "Deployed greeting template to $opencode_config_agents"
		else
			print_error "Failed to deploy greeting template to $opencode_config_agents"
		fi
	fi

	# Deploy Codex global AGENTS.md guidance
	_deploy_codex_instructions

	# Deploy Cursor AGENTS.md (Cursor reads ~/.cursor/rules/*.md as context)
	_deploy_cursor_agents_reference

	# Deploy Droid AGENTS.md (Droid reads ~/.factory/skills/*.md as context)
	_deploy_droid_agents_reference

	return 0
}

# Share Codex's native guidance installer with setup/update and the adapter.
_deploy_codex_instructions() {
	local codex_dir="${CODEX_HOME:-$HOME/.codex}"
	if [[ ! -d "$codex_dir" ]] && ! command -v codex >/dev/null 2>&1; then
		return 0
	fi
	local helper_dir
	helper_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)" || return 1
	python3 "$helper_dir/codex-setup.py" guidance || return 1
	return 0
}

# Deploy AGENTS.md reference to Cursor rules directory.
# Cursor reads ~/.cursor/rules/*.md files as additional context.
_deploy_cursor_agents_reference() {
	local cursor_dir="$HOME/.cursor"
	local rules_dir="$cursor_dir/rules"
	local agents_file="$rules_dir/aidevops.md"

	# Only deploy if Cursor is installed or config dir exists
	if [[ ! -d "$cursor_dir" ]] && ! command -v cursor >/dev/null 2>&1 && ! command -v agent >/dev/null 2>&1; then
		return 0
	fi

	mkdir -p "$rules_dir"

	local reference_content="$_AIDEVOPS_REFERENCE_LINE"

	if [[ -f "$agents_file" ]]; then
		# shellcheck disable=SC2088  # Tilde is a literal grep pattern, not a path
		if grep -q '~/.aidevops/agents/AGENTS.md' "$agents_file" 2>/dev/null; then
			print_info "Cursor rules/aidevops.md already has aidevops reference"
			return 0
		fi
	fi

	echo "$reference_content" >"$agents_file"
	print_success "Deployed aidevops reference to $agents_file"
	return 0
}

# Deploy AGENTS.md reference to Droid skills directory.
# Droid reads ~/.factory/skills/*.md files as additional context.
_deploy_droid_agents_reference() {
	local factory_dir="$HOME/.factory"
	local skills_dir="$factory_dir/skills"
	local agents_file="$skills_dir/aidevops.md"

	# Only deploy if Droid is installed or config dir exists
	if [[ ! -d "$factory_dir" ]] && ! command -v droid >/dev/null 2>&1; then
		return 0
	fi

	mkdir -p "$skills_dir"

	local reference_content="$_AIDEVOPS_REFERENCE_LINE"

	if [[ -f "$agents_file" ]]; then
		# shellcheck disable=SC2088  # Tilde is a literal grep pattern, not a path
		if grep -q '~/.aidevops/agents/AGENTS.md' "$agents_file" 2>/dev/null; then
			print_info "Droid skills/aidevops.md already has aidevops reference"
			return 0
		fi
	fi

	echo "$reference_content" >"$agents_file"
	print_success "Deployed aidevops reference to $agents_file"
	return 0
}
