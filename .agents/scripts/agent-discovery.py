# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn

import importlib.util
import json
import os
import sys
from pathlib import Path

# Add lib directory and scripts directory to path for shared utilities
_SCRIPT_DIR = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.join(_SCRIPT_DIR, 'lib'))
if _SCRIPT_DIR not in sys.path:
    sys.path.insert(0, _SCRIPT_DIR)
from discovery_utils import atomic_json_write, sanitize_anthropic_set_cache_key
from opencode_config_backup import snapshot_opencode_config
from opencode_v2_mcp_migrate import mcp_server_to_v1, mcp_server_to_v2
from agent_config import (
    discover_primary_agents, validate_subagent_refs,
    apply_disabled_agents, sort_key, display_to_filename,
    managed_external_directories,
)
from agent_prompt_refs import prune_missing_prompt_agents
from interactive_profiles import merge_generated_profiles, select_coordinator
from opencode_operator_agents import extend_opencode_operator_subagents
from subagent_validation import PLUGIN_ACTIVATION_SUBAGENTS
from mcp_config import (
    apply_mcp_loading_policy, remove_deprecated_mcps,
    register_standard_mcps,
)

output_format = sys.argv[2]

agents_dir = os.path.expanduser("~/.aidevops/agents")
OPENCODE_SHARED_CONFIG_PATH = os.path.expanduser("~/.config/opencode/opencode.json")


_PROFILE_MODULE = None
_PROFILE_DOCUMENT = None


def _load_profile_module():
    """Load opencode-runtime-profile.py once for shared profile and safety checks."""
    global _PROFILE_MODULE
    if _PROFILE_MODULE is not None:
        return _PROFILE_MODULE
    helper = Path(__file__).resolve().parent / 'opencode-runtime-profile.py'
    try:
        spec = importlib.util.spec_from_file_location('opencode_runtime_profile', helper)
        module = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(module)
        _PROFILE_MODULE = module
        return module
    except (AttributeError, ImportError, OSError, SyntaxError):
        return None


def _shared_profile_selector():
    """Load the shared-config profile selector from opencode-runtime-profile.py.

    The selector ignores an AIDEVOPS_OPENCODE_PROFILE exported by the isolated
    opencode2 shim, refuses V2 schema when global `opencode` is 1.x, and fails
    safe to v1 when the helper or binary is unavailable (GH#38922, GH#42542).
    """
    module = _load_profile_module()
    if module is not None and hasattr(module, 'shared_config_profile'):
        return module.shared_config_profile
    return lambda _document: 'v1'


def _global_opencode_is_v1():
    """Return True when the installed global `opencode` binary probes as V1."""
    module = _load_profile_module()
    if module is None or _PROFILE_DOCUMENT is None or not hasattr(module, 'installed_profile'):
        return False
    return module.installed_profile(_PROFILE_DOCUMENT) == 'v1'


def _load_opencode_profile():
    """Load the selected OpenCode major from the shared runtime profile."""
    global _PROFILE_DOCUMENT
    candidates = [
        os.environ.get('AIDEVOPS_OPENCODE_PROFILE_FILE'),
        os.path.join(agents_dir, 'configs', 'opencode-runtime-profiles.json'),
        str(Path(__file__).resolve().parent.parent / 'configs' / 'opencode-runtime-profiles.json'),
    ]
    select_profile = _shared_profile_selector()
    for candidate in filter(None, candidates):
        try:
            with open(candidate, 'r', encoding='utf-8') as handle:
                document = json.load(handle)
            _PROFILE_DOCUMENT = document
            profile_id = select_profile(document)
            profile = document['profiles'][profile_id]
            return profile_id, profile
        except (FileNotFoundError, OSError, KeyError, json.JSONDecodeError):
            continue
    return 'v1', {
        'configAgentKey': 'agent',
        'configPermissionKey': 'permission',
        'configPluginKey': 'plugin',
        'pluginEntry': 'index.mjs',
        'pluginConfigTarget': 'index.mjs',
    }


OPENCODE_PROFILE_ID, OPENCODE_PROFILE = _load_opencode_profile()

# =============================================================================
# DISCOVER PRIMARY AGENTS
# =============================================================================

primary_agents, sorted_agents, subagent_filtered_count = discover_primary_agents(agents_dir)
operator_subagents = (extend_opencode_operator_subagents(primary_agents)
                      | PLUGIN_ACTIVATION_SUBAGENTS
                      if output_format == 'opencode-json' else set())

# Validate subagent references
missing_refs = validate_subagent_refs(primary_agents, agents_dir, display_to_filename,
                                      operator_subagents)
if missing_refs:
    for agent, ref in missing_refs:
        print(f"  Warning: {agent} references subagent '{ref}' but no {ref}.md found", file=sys.stderr)

# =============================================================================
# OUTPUT — Runtime-specific
# =============================================================================


def _permission_map_to_rules(permission, tools=None):
    """Convert V1 permission/tool maps to V2 ordered rules."""
    rules = []
    for action, enabled in (tools or {}).items():
        if isinstance(enabled, bool):
            rules.append({'action': action, 'resource': '*', 'effect': 'allow' if enabled else 'deny'})
    for action, value in (permission or {}).items():
        if isinstance(value, str):
            rules.append({'action': action, 'resource': '*', 'effect': value})
        elif isinstance(value, dict):
            for resource, effect in value.items():
                rules.append({'action': action, 'resource': resource, 'effect': effect})
    return rules


def _agent_to_v2(agent):
    result = {
        key: value for key, value in agent.items()
        if key not in {'prompt', 'permission', 'tools', 'temperature'}
    }
    if agent.get('prompt'):
        result['system'] = agent['prompt']
    if agent.get('temperature') is not None:
        result.setdefault('request', {}).setdefault('body', {})['temperature'] = agent['temperature']
    rules = _permission_map_to_rules(agent.get('permission'), agent.get('tools'))
    if rules:
        result['permissions'] = rules
    return result


def _rules_to_permission_map(rules):
    permission = {}
    for rule in rules or []:
        action = rule.get('action')
        resource = rule.get('resource', '*')
        effect = rule.get('effect')
        if not action or effect not in {'allow', 'deny', 'ask'}:
            continue
        if resource == '*':
            permission[action] = effect
        else:
            current = permission.get(action)
            if not isinstance(current, dict):
                current = {}
                permission[action] = current
            current[resource] = effect
    return permission


def _agent_to_v1(agent):
    result = {
        key: value for key, value in agent.items()
        if key not in {'system', 'permissions', 'request'}
    }
    if agent.get('system'):
        result['prompt'] = agent['system']
    if agent.get('request', {}).get('body', {}).get('temperature') is not None:
        result['temperature'] = agent['request']['body']['temperature']
    permission = _rules_to_permission_map(agent.get('permissions'))
    if permission:
        result['permission'] = permission
    return result


def _merge_dict_field(source_val, target_val):
    """Merge legacy and native settings dicts without mutating inputs."""
    if isinstance(source_val, dict) and isinstance(target_val, dict):
        return {**source_val, **target_val}
    if isinstance(target_val, dict):
        return dict(target_val)
    if isinstance(source_val, dict):
        return dict(source_val)
    return target_val if target_val is not None else source_val


def _convert_provider_entry(provider, package_keys, settings_keys):
    """Rename provider package/settings fields while retaining model metadata."""
    source_package, target_package = package_keys
    source_settings, target_settings = settings_keys
    result = {
        key: value for key, value in provider.items()
        if key not in {source_package, source_settings, target_settings, 'models'}
    }
    if provider.get(source_package) and not result.get(target_package):
        result[target_package] = provider[source_package]
    merged_settings = _merge_dict_field(provider.get(source_settings), provider.get(target_settings))
    if merged_settings:
        result[target_settings] = merged_settings
    if isinstance(provider.get('models'), dict):
        converted_models = {}
        for name, model in provider['models'].items():
            if not isinstance(model, dict):
                converted_models[name] = model
                continue
            converted_model = {
                key: value for key, value in model.items()
                if key not in {source_settings, target_settings}
            }
            model_settings = _merge_dict_field(model.get(source_settings), model.get(target_settings))
            if model_settings:
                converted_model[target_settings] = model_settings
            converted_models[name] = converted_model
        result['models'] = converted_models
    return result


def _provider_entry_to_v2(provider, provider_name=None):
    """Convert one V1/V2 provider entry to the V2 config schema."""
    result = _convert_provider_entry(provider, ('npm', 'package'), ('options', 'settings'))
    settings = result.get('settings')
    if isinstance(settings, dict) and 'setCacheKey' in settings:
        cache_key_flag = settings.pop('setCacheKey')
        # OpenCode V2 migrates legacy options.setCacheKey to compatibility.supportsPromptCacheKey
        # instead of provider.settings, which is forwarded to upstream request bodies (GH#43254).
        # Drop it outright for Anthropic, which uses native cache_control and rejects setCacheKey.
        if provider_name != 'anthropic' and isinstance(cache_key_flag, bool):
            compat = dict(result.get('compatibility')) if isinstance(result.get('compatibility'), dict) else {}
            compat.setdefault('supportsPromptCacheKey', cache_key_flag)
            result['compatibility'] = compat
        if not settings:
            result.pop('settings', None)
    models = result.get('models')
    if isinstance(models, dict):
        for model in models.values():
            if not isinstance(model, dict):
                continue
            model_settings = model.get('settings')
            if isinstance(model_settings, dict) and 'setCacheKey' in model_settings:
                model_settings.pop('setCacheKey', None)
                if not model_settings:
                    model.pop('settings', None)
    return result


def _provider_entry_to_v1(provider):
    """Convert one V2/V1 provider entry to the V1 config schema."""
    return _convert_provider_entry(provider, ('package', 'npm'), ('settings', 'options'))


def _update_providers(config):
    """Normalize providers for the selected runtime while retaining entries."""
    if OPENCODE_PROFILE_ID == 'v2':
        legacy = config.pop('provider', {})
        native = config.pop('providers', {})
        merged = {}
        if isinstance(legacy, dict):
            for name, provider in legacy.items():
                converted = _provider_entry_to_v2(provider, name) if isinstance(provider, dict) else provider
                if name == 'anthropic' and isinstance(converted, dict) and not converted:
                    continue
                merged[name] = converted
        if isinstance(native, dict):
            for name, provider in native.items():
                converted = _provider_entry_to_v2(provider, name) if isinstance(provider, dict) else provider
                if name == 'anthropic' and isinstance(converted, dict) and not converted:
                    continue
                merged[name] = converted
        config['providers'] = merged
        return
    v2_providers = config.pop('providers', {})
    v1_providers = config.pop('provider', {})
    merged = {}
    if isinstance(v2_providers, dict):
        for name, provider in v2_providers.items():
            merged[name] = _provider_entry_to_v1(provider) if isinstance(provider, dict) else provider
    if isinstance(v1_providers, dict):
        for name, provider in v1_providers.items():
            merged[name] = _provider_entry_to_v1(provider) if isinstance(provider, dict) else provider
    config['provider'] = merged


def _mcp_server_to_v2(server):
    return mcp_server_to_v2(server)


def _mcp_server_to_v1(server):
    return mcp_server_to_v1(server)


def _update_mcp(config):
    """Normalize persisted MCP servers for the selected runtime schema."""
    existing = config.get('mcp', {})
    if not isinstance(existing, dict):
        existing = {}
    if OPENCODE_PROFILE_ID == 'v2':
        servers = existing.get('servers', existing)
        timeout = existing.get('timeout') if 'servers' in existing else None
        normalized = {
            name: _mcp_server_to_v2(server) if isinstance(server, dict) else server
            for name, server in servers.items()
        }
        config['mcp'] = {'servers': normalized}
        if timeout:
            config['mcp']['timeout'] = timeout
        return
    servers = existing.get('servers', existing)
    config['mcp'] = {
        name: _mcp_server_to_v1(server) if isinstance(server, dict) else server
        for name, server in servers.items()
    }


def _update_opencode_agents(config, sorted_agents_local, primary_agents_local, config_path):
    """Update agent config in opencode.json, guarding against empty discovery."""
    if not primary_agents_local:
        print("  WARNING: No primary agents discovered — skipping agent config update", file=sys.stderr)
        print("  (agents directory may be empty or deploy incomplete)", file=sys.stderr)
        return
    apply_disabled_agents(sorted_agents_local)
    if OPENCODE_PROFILE_ID == 'v2':
        existing = config.pop('agents', config.pop('agent', {}))
        existing = {
            name: _agent_to_v2(agent) if isinstance(agent, dict) and (
                'permission' in agent or 'tools' in agent or 'prompt' in agent
            ) else agent
            for name, agent in existing.items()
        }
        converted = {name: _agent_to_v2(agent) for name, agent in sorted_agents_local.items()}
        config['agents'] = merge_generated_profiles(existing, converted, config_path, _agent_to_v2)
        prune_missing_prompt_agents(config['agents'], agents_dir)
    else:
        existing = config.pop('agent', config.pop('agents', {}))
        existing = {
            name: _agent_to_v1(agent) if isinstance(agent, dict) and (
                'permissions' in agent or 'system' in agent or 'request' in agent
            ) else agent
            for name, agent in existing.items()
        }
        converted = {
            name: _agent_to_v1(agent) if 'permissions' in agent else agent
            for name, agent in sorted_agents_local.items()
        }
        config['agent'] = merge_generated_profiles(existing, converted, config_path, _agent_to_v1)
        prune_missing_prompt_agents(config['agent'], agents_dir)
    select_coordinator(config, config['agents'] if OPENCODE_PROFILE_ID == 'v2' else config['agent'])


def _merge_instructions(config):
    """Merge aidevops AGENTS.md into instructions list, preserving user entries."""
    instructions_path = os.path.expanduser("~/.aidevops/agents/AGENTS.md")
    if not os.path.exists(instructions_path):
        return
    existing = config.get('instructions', [])
    if not isinstance(existing, list):
        existing = [existing] if existing else []
    if instructions_path not in existing:
        existing.append(instructions_path)
    config['instructions'] = existing


def _ensure_plugin_registered(config):
    """Ensure the aidevops plugin is registered in opencode config."""
    target = OPENCODE_PROFILE['pluginConfigTarget']
    stable_v2_dir = os.path.expanduser(f"~/.aidevops/plugins/opencode-aidevops/{target}")
    if OPENCODE_PROFILE_ID == 'v2' and os.path.isfile(os.path.join(stable_v2_dir, 'index.mjs')):
        aidevops_plugin_url = "file://" + stable_v2_dir
    else:
        aidevops_plugin_url = "file://" + os.path.expanduser(
            f"~/.aidevops/agents/plugins/opencode-aidevops/{target}"
        )
    plugin_key = OPENCODE_PROFILE['configPluginKey']
    other_key = 'plugin' if plugin_key == 'plugins' else 'plugins'
    plugin_list = config.pop(plugin_key, config.pop(other_key, []))
    if not isinstance(plugin_list, list):
        plugin_list = [plugin_list] if plugin_list else []
    plugin_list = [entry for entry in plugin_list if not (
        isinstance(entry, str) and '/plugins/opencode-aidevops/' in entry
    )]
    if aidevops_plugin_url not in plugin_list:
        plugin_list.append(aidevops_plugin_url)
        print(f"  Re-registered aidevops plugin (was missing from config)", file=sys.stderr)
    config[plugin_key] = plugin_list


def _sanitize_provider_config(config):
    """Clean up unsupported Anthropic setCacheKey entries (GH#43254)."""
    sanitize_anthropic_set_cache_key(config, profile=OPENCODE_PROFILE_ID)


def _persist_managed_external_directories(config):
    """Persist managed path allows for built-in agents and live config reloads.

    The plugin applies the same rules at startup, including per-agent overrides.
    Persisting the top-level rules also covers OpenCode's built-in delegated
    agents and lets a running process observe updated policy when config reload
    is available. Keep this list aligned with config-hook.mjs.
    """
    if OPENCODE_PROFILE_ID == 'v2':
        legacy = config.pop('permission', {})
        rules = config.get('permissions', [])
        if not isinstance(rules, list):
            rules = []
        rules.extend(_permission_map_to_rules(legacy, config.pop('tools', {})))
        managed_paths = managed_external_directories()
        rules = [rule for rule in rules if not (
            rule.get('action') == 'external_directory' and rule.get('resource') in managed_paths
        )]
        rules.extend({
            'action': 'external_directory',
            'resource': path,
            'effect': 'allow',
        } for path in managed_paths)
        config['permissions'] = rules
        return

    config.pop('permissions', None)
    permission = config.get('permission')
    if isinstance(permission, str):
        permission = {'*': permission, 'external_directory': {'*': permission}}
        config['permission'] = permission
    elif not isinstance(permission, dict):
        permission = {}
        config['permission'] = permission

    existing = permission.get('external_directory')
    if existing == 'allow':
        return
    rules = {'*': existing} if isinstance(existing, str) else dict(existing or {})
    managed_paths = managed_external_directories()
    worktree_base = managed_paths[6]
    if worktree_base != '~/Git/_worktrees':
        rules.pop('~/Git/_worktrees', None)
        rules.pop('~/Git/_worktrees/**', None)
    for path in managed_paths:
        rules.pop(path, None)
        rules[path] = 'allow'
    permission['external_directory'] = rules


def output_opencode_json():
    """Write agent config to opencode.json."""
    import shutil

    config_path = OPENCODE_SHARED_CONFIG_PATH
    try:
        with open(config_path, 'r', encoding='utf-8') as f:
            config = json.load(f)
    except FileNotFoundError:
        config = {"$schema": "https://opencode.ai/config.json"}
    except (OSError, json.JSONDecodeError) as e:
        print(f"Error: Failed to load {config_path}: {e}", file=sys.stderr)
        sys.exit(1)

    # Keep OpenCode updates behind the framework-controlled runtime profile.
    if OPENCODE_PROFILE_ID == 'v2':
        config.pop('autoupdate', None)
        config['update'] = 'disable'
    else:
        config.pop('update', None)
        config['autoupdate'] = False
    _update_opencode_agents(config, sorted_agents, primary_agents, config_path)
    _merge_instructions(config)
    _ensure_plugin_registered(config)
    _update_providers(config)
    _sanitize_provider_config(config)
    _persist_managed_external_directories(config)

    _update_mcp(config)
    if OPENCODE_PROFILE_ID == 'v1':
        config.setdefault('tools', {})

    bun_path = shutil.which('bun')
    npx_path = shutil.which('npx')
    pkg_runner = f"{bun_path} x" if bun_path else (npx_path or "npx")

    if OPENCODE_PROFILE_ID == 'v1':
        apply_mcp_loading_policy(config)
        remove_deprecated_mcps(config)
        register_standard_mcps(config, bun_path, pkg_runner)
    else:
        # V2 MCP registration is owned by the plugin's mcp.transform adapter.
        # User-defined and previously persisted entries remain under mcp.servers.
        pass

    if OPENCODE_PROFILE_ID == 'v2' and _global_opencode_is_v1():
        print(
            f"Error: Refusing to write V2 schema to {config_path} while global opencode is V1",
            file=sys.stderr,
        )
        sys.exit(1)

    payload_bytes = json.dumps(config, indent=2).encode('utf-8')
    snapshot_path = snapshot_opencode_config(config_path, payload_bytes)
    if snapshot_path:
        print(f"  Backed up opencode.json to {os.path.dirname(snapshot_path)}")

    atomic_json_write(config_path, config)

    print(f"  Updated {len(primary_agents)} primary agents in opencode.json ({OPENCODE_PROFILE_ID})")
    if subagent_filtered_count > 0:
        print(f"  Subagent filtering: {subagent_filtered_count} agents have permission.task rules")
    prompt_count = sum(1 for name, cfg in sorted_agents.items() if "prompt" in cfg)
    if prompt_count > 0:
        print(f"  Canonical source prompts: {prompt_count} primary agents")


def _build_hook_entry():
    """Return the git safety hook entry dict."""
    return {"type": "command", "command": "$HOME/.aidevops/hooks/git_safety_guard.py"}


def _ensure_bash_hook(settings):
    """Ensure command and Edit|Write hook surfaces are registered."""
    hook_command = "$HOME/.aidevops/hooks/git_safety_guard.py"
    hook_entry = _build_hook_entry()
    settings.setdefault("hooks", {}).setdefault("PreToolUse", [])
    changed = False
    for required_matcher in ("Bash", "Edit|Write"):
        for rule in settings["hooks"]["PreToolUse"]:
            if rule.get("matcher") != required_matcher:
                continue
            existing_commands = [h.get("command", "") for h in rule.get("hooks", [])]
            if hook_command not in existing_commands:
                rule.setdefault("hooks", []).append(hook_entry)
                changed = True
            break
        else:
            settings["hooks"]["PreToolUse"].append(
                {"matcher": required_matcher, "hooks": [hook_entry]}
            )
            changed = True
    return changed


def _build_permission_rules():
    """Return (allow_rules, deny_rules, ask_rules) for Claude Code settings."""
    allow_rules = [
        "Read(~/.aidevops/**)", "Bash(~/.aidevops/agents/scripts/*)",
        "Bash(git status)", "Bash(git status *)", "Bash(git log *)",
        "Bash(git diff *)", "Bash(git diff)", "Bash(git branch *)",
        "Bash(git branch)", "Bash(git show *)", "Bash(git rev-parse *)",
        "Bash(git ls-files *)", "Bash(git ls-files)", "Bash(git remote -v)",
        "Bash(git stash list)", "Bash(git tag *)", "Bash(git tag)",
        "Bash(git add *)", "Bash(git add .)", "Bash(git commit *)",
        "Bash(git checkout -b *)", "Bash(git switch -c *)", "Bash(git switch *)",
        "Bash(git push *)", "Bash(git push)", "Bash(git pull *)", "Bash(git pull)",
        "Bash(git fetch *)", "Bash(git fetch)", "Bash(git merge *)",
        "Bash(git rebase *)", "Bash(git stash *)", "Bash(git worktree *)",
        "Bash(git branch -d *)", "Bash(git push --force-with-lease *)",
        "Bash(git push --force-if-includes *)",
        "Bash(gh pr *)", "Bash(gh issue *)", "Bash(gh run *)", "Bash(gh api *)",
        "Bash(gh repo *)", "Bash(gh auth status *)", "Bash(gh auth status)",
        "Bash(npm run *)", "Bash(npm test *)", "Bash(npm test)",
        "Bash(npm install *)", "Bash(npm install)", "Bash(npm ci)",
        "Bash(npx *)", "Bash(bun *)", "Bash(pnpm *)", "Bash(yarn *)",
        "Bash(node *)", "Bash(python3 *)", "Bash(python *)", "Bash(pip *)",
        "Bash(fd *)", "Bash(rg *)", "Bash(find *)", "Bash(grep *)",
        "Bash(wc *)", "Bash(ls *)", "Bash(ls)", "Bash(tree *)",
        "Bash(shellcheck *)", "Bash(eslint *)", "Bash(prettier *)", "Bash(tsc *)",
        "Bash(which *)", "Bash(command -v *)", "Bash(uname *)", "Bash(date *)",
        "Bash(pwd)", "Bash(whoami)", "Bash(cat *)", "Bash(head *)", "Bash(tail *)",
        "Bash(sort *)", "Bash(uniq *)", "Bash(cut *)", "Bash(awk *)", "Bash(sed *)",
        "Bash(jq *)", "Bash(basename *)", "Bash(dirname *)", "Bash(realpath *)",
        "Bash(readlink *)", "Bash(stat *)", "Bash(file *)", "Bash(diff *)",
        "Bash(mkdir *)", "Bash(touch *)", "Bash(cp *)", "Bash(mv *)",
        "Bash(chmod *)", "Bash(echo *)", "Bash(printf *)", "Bash(test *)",
        "Bash([ *)", "Bash(claude *)",
    ]
    deny_rules = [
        "Read(./.env)", "Read(./.env.*)", "Read(./secrets/**)",
        "Read(./**/credentials.json)", "Read(./**/.env)", "Read(./**/.env.*)",
        "Read(~/.config/aidevops/credentials.sh)",
        # Runtime capability/secret layer; command classification is delegated
        # to command-policy-helper.py through the PreToolUse hook.
        "Bash(sudo *)", "Bash(chmod 777 *)",
        "Bash(gopass show *)", "Bash(pass show *)", "Bash(op read *)",
        "Bash(cat ~/.config/aidevops/credentials.sh)",
    ]
    ask_rules = [
        "Bash(rm -r *)",
        "Bash(docker *)", "Bash(docker-compose *)", "Bash(orbctl *)",
    ]
    return allow_rules, deny_rules, ask_rules


def _merge_rules(existing, new_rules):
    """Append new_rules not already in existing. Returns True if any added."""
    added = False
    for rule in new_rules:
        if rule not in existing:
            existing.append(rule)
            added = True
    return added


def _clean_expanded_path_rules(permissions):
    """Remove expanded-path allow rules from prior versions. Returns changed flag."""
    home = os.path.expanduser("~")
    existing_allow = permissions.get("allow", [])
    cleaned = [r for r in existing_allow if not (r.startswith(home + "/") and "(" not in r)]
    if len(cleaned) != len(existing_allow):
        permissions["allow"] = cleaned
        return True
    return False


def _clean_legacy_command_safety_rules(permissions):
    """Remove framework-owned permission decisions migrated to shared policy."""
    legacy = {
        "Bash(git push --force *)", "Bash(git push -f *)",
        "Bash(git reset --hard *)", "Bash(git reset --hard)",
        "Bash(git clean -f *)", "Bash(git clean -f)",
        "Bash(git checkout -- *)", "Bash(git branch -D *)",
        "Bash(rm -rf /)", "Bash(rm -rf /*)", "Bash(rm -rf ~)",
        "Bash(rm -rf ~/*)", "Bash(rm -rf *)",
        "Bash(curl *)", "Bash(wget *)",
    }
    changed = False
    for bucket in ("deny", "ask"):
        existing = permissions.get(bucket, [])
        cleaned = [rule for rule in existing if rule not in legacy]
        if cleaned != existing:
            permissions[bucket] = cleaned
            changed = True
    return changed


def output_claude_settings():
    """Update ~/.claude/settings.json with hooks and permissions."""
    settings_path = os.path.expanduser("~/.claude/settings.json")
    try:
        with open(settings_path, 'r') as f:
            settings = json.load(f)
    except (json.JSONDecodeError, FileNotFoundError):
        settings = {}

    changed = _ensure_bash_hook(settings)

    permissions = settings.setdefault("permissions", {})
    if _clean_expanded_path_rules(permissions):
        changed = True
    if _clean_legacy_command_safety_rules(permissions):
        changed = True

    allow_rules, deny_rules, ask_rules = _build_permission_rules()
    allow_list = permissions.setdefault("allow", [])
    deny_list = permissions.setdefault("deny", [])
    ask_list = permissions.setdefault("ask", [])

    if _merge_rules(allow_list, allow_rules):
        changed = True
    if _merge_rules(deny_list, deny_rules):
        changed = True
    if _merge_rules(ask_list, ask_rules):
        changed = True

    settings["permissions"] = permissions

    if "$schema" not in settings:
        settings["$schema"] = "https://json.schemastore.org/claude-code-settings.json"
        changed = True

    if changed:
        os.makedirs(os.path.dirname(settings_path), exist_ok=True)
        atomic_json_write(settings_path, settings, trailing_newline=True)
        print(f"  Updated {settings_path}")
    else:
        print(f"  {settings_path} (no changes needed)")

    print(f"  Discovered {len(primary_agents)} primary agents")


if output_format == "opencode-json":
    output_opencode_json()
elif output_format == "claude-settings":
    output_claude_settings()
else:
    print(f"Unknown output format: {output_format}", file=sys.stderr)
    sys.exit(1)
