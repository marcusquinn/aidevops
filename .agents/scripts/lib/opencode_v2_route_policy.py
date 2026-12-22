# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Marcus Quinn
"""Operator policy shared by V2 startup checks; mirrored by v2-route-policy.mjs."""

import os


def _allowlist(key):
    return {item.strip() for item in os.getenv(key, '').split(',') if item.strip()}


def _allowed(config, provider, model, headless):
    enabled = config.get('enabled_providers')
    disabled = config.get('disabled_providers', [])
    if not isinstance(disabled, list) or provider in disabled:
        return False
    if enabled is not None and (not isinstance(enabled, list) or provider not in enabled):
        return False
    providers = _allowlist('AIDEVOPS_PROVIDER_ALLOWLIST')
    models = _allowlist('AIDEVOPS_MODEL_ALLOWLIST')
    workers = _allowlist('AIDEVOPS_HEADLESS_PROVIDER_ALLOWLIST') if headless else set()
    if (providers and provider not in providers) or (workers and provider not in workers):
        return False
    if models and not any(item == model if model else item.startswith(provider + '/') for item in models):
        return False
    return provider not in ('opencode', 'openrouter') or any((providers, workers, models, enabled))


def _headless_ignores_default(model, headless, acp):
    """Headless launches pass -m explicitly and ignore excluded interactive defaults."""
    if not (model and headless and not acp):
        return False
    provider, _, name = model.partition('/')
    workers = _allowlist('AIDEVOPS_HEADLESS_PROVIDER_ALLOWLIST')
    return bool(provider and name and workers and provider not in workers)


def route_errors(config, authenticated, model, headless, acp):
    """Validate the exact provider, or permitted auth for model-less workers."""
    reasons = []
    if _headless_ignores_default(model, headless, acp):
        model = None
    if model:
        provider, _, name = model.partition('/')
        if not provider or not name:
            reasons.append('V2 model must be provider/model')
        elif not _allowed(config, provider, model, headless):
            reasons.append(f'V2 provider/model not allowed: {model}')
        elif provider not in authenticated:
            reasons.append(f'no V2 auth configured for {provider}')
    else:
        if not any(_allowed(config, p, None, headless) for p in authenticated):
            reasons.append('no V2 auth configured for an allowed provider')
        if acp or not headless:
            reasons.append('no model in V2 opencode.json' + ('' if acp else ' or state/opencode/model.json'))
    return reasons
