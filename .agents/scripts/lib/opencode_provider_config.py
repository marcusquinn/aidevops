# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
"""OpenCode provider config normalization and sanitization (GH#43254).

Converts provider entries between OpenCode V1 (provider/npm/options) and
V2 (providers/package/settings) schemas and strips unsupported Anthropic
setCacheKey fields that OpenCode V2 forwards into /v1/messages bodies.
"""


def _pop_key_if_matching(mapping, key_name, only_true):
    """Pop key_name from mapping when present and matching the boolean filter."""
    if not isinstance(mapping, dict) or key_name not in mapping:
        return False
    if only_true and mapping[key_name] is not True:
        return False
    mapping.pop(key_name, None)
    return True


def _prune_bucket_key(container, bucket_key, key_name, only_true):
    """Remove key_name from container[bucket_key] and drop the bucket if empty."""
    bucket = container.get(bucket_key)
    if not _pop_key_if_matching(bucket, key_name, only_true):
        return
    if not bucket:
        container.pop(bucket_key, None)


def _prune_provider_key(providers, provider_name, bucket_key, key_name, only_true=False):
    """Remove key_name from a provider entry and its models, pruning empty dicts."""
    entry = providers.get(provider_name) if isinstance(providers, dict) else None
    if not isinstance(entry, dict):
        return
    _prune_bucket_key(entry, bucket_key, key_name, only_true)
    models = entry.get('models')
    if isinstance(models, dict):
        for model in models.values():
            if isinstance(model, dict):
                _prune_bucket_key(model, bucket_key, key_name, only_true)
    if not entry:
        providers.pop(provider_name, None)


def sanitize_anthropic_set_cache_key(config, profile='v1'):
    """Strip unsupported Anthropic setCacheKey entries while preserving other settings."""
    _prune_provider_key(config.get('providers'), 'anthropic', 'settings', 'setCacheKey')
    _prune_provider_key(config.get('providers'), 'anthropic', 'options', 'setCacheKey')
    _prune_provider_key(
        config.get('provider'), 'anthropic', 'options', 'setCacheKey', only_true=(profile != 'v2')
    )
    _prune_provider_key(config.get('provider'), 'anthropic', 'settings', 'setCacheKey')


def _merge_dict_field(source_val, target_val):
    """Merge legacy and native settings dicts without mutating inputs."""
    if isinstance(source_val, dict) and isinstance(target_val, dict):
        return {**source_val, **target_val}
    if isinstance(target_val, dict):
        return dict(target_val)
    if isinstance(source_val, dict):
        return dict(source_val)
    return target_val if target_val is not None else source_val


def _convert_model_entry(model, source_settings, target_settings):
    """Rename settings/options on one model metadata dict."""
    if not isinstance(model, dict):
        return model
    converted = {k: v for k, v in model.items() if k not in {source_settings, target_settings}}
    merged = _merge_dict_field(model.get(source_settings), model.get(target_settings))
    if merged:
        converted[target_settings] = merged
    return converted


def _convert_provider_entry(provider, package_keys, settings_keys):
    """Rename provider package/settings fields while retaining model metadata."""
    source_pkg, target_pkg = package_keys
    source_cfg, target_cfg = settings_keys
    result = {k: v for k, v in provider.items() if k not in {source_pkg, source_cfg, target_cfg, 'models'}}
    if provider.get(source_pkg) and not result.get(target_pkg):
        result[target_pkg] = provider[source_pkg]
    merged_cfg = _merge_dict_field(provider.get(source_cfg), provider.get(target_cfg))
    if merged_cfg:
        result[target_cfg] = merged_cfg
    models = provider.get('models')
    if isinstance(models, dict):
        result['models'] = {n: _convert_model_entry(m, source_cfg, target_cfg) for n, m in models.items()}
    return result


def _strip_v2_set_cache_key(entry, provider_name):
    """Remove V1 setCacheKey from V2 settings; preserve non-Anthropic compatibility."""
    settings = entry.get('settings')
    if isinstance(settings, dict) and 'setCacheKey' in settings:
        flag = settings.pop('setCacheKey')
        if provider_name != 'anthropic' and isinstance(flag, bool):
            compat = dict(entry.get('compatibility')) if isinstance(entry.get('compatibility'), dict) else {}
            compat.setdefault('supportsPromptCacheKey', flag)
            entry['compatibility'] = compat
        if not settings:
            entry.pop('settings', None)
    models = entry.get('models')
    if isinstance(models, dict):
        for model in models.values():
            if isinstance(model, dict):
                _prune_bucket_key(model, 'settings', 'setCacheKey', only_true=False)


def provider_entry_to_v2(provider, provider_name=None):
    """Convert one V1/V2 provider entry to the V2 config schema."""
    result = _convert_provider_entry(provider, ('npm', 'package'), ('options', 'settings'))
    _strip_v2_set_cache_key(result, provider_name)
    return result


def provider_entry_to_v1(provider):
    """Convert one V2/V1 provider entry to the V1 config schema."""
    return _convert_provider_entry(provider, ('package', 'npm'), ('settings', 'options'))


def _merge_provider_bucket(merged, bucket, converter, drop_empty_anthropic):
    """Convert and merge entries from one provider mapping into merged."""
    if not isinstance(bucket, dict):
        return
    for name, provider in bucket.items():
        converted = converter(provider, name) if isinstance(provider, dict) else provider
        if drop_empty_anthropic and name == 'anthropic' and isinstance(converted, dict) and not converted:
            continue
        merged[name] = converted


def update_providers(config, profile_id):
    """Normalize providers for the selected OpenCode profile while retaining entries."""
    merged = {}
    if profile_id == 'v2':
        _merge_provider_bucket(merged, config.pop('provider', {}), provider_entry_to_v2, True)
        _merge_provider_bucket(merged, config.pop('providers', {}), provider_entry_to_v2, True)
        config['providers'] = merged
        return
    _merge_provider_bucket(merged, config.pop('providers', {}), lambda p, _n: provider_entry_to_v1(p), False)
    _merge_provider_bucket(merged, config.pop('provider', {}), lambda p, _n: provider_entry_to_v1(p), False)
    config['provider'] = merged
