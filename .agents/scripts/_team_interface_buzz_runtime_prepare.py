"""Owner-only Buzz environment preparation for one trusted ACP process."""

# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn

import difflib
import hashlib
import importlib.util
import os
from pathlib import Path
import re
import secrets

from _team_interface_buzz_runtime_io import RuntimeError, atomic_write, canonical_payload


SCRIPT_DIR = Path(__file__).resolve().parent
ROSTER_SCRIPT = SCRIPT_DIR / "team-interface-agent-roster.py"
SNAPSHOT_SCRIPT = SCRIPT_DIR / "team-interface-buzz-team-snapshot.py"
NONCE_PATTERN = re.compile(r"^[a-f0-9]{32}$")


def load_module(name, source, unavailable_message):
    """Load one registered team-interface Python module."""
    spec = importlib.util.spec_from_file_location(name, source)
    if spec is None or spec.loader is None:
        raise RuntimeError(unavailable_message)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def hash_ref(*values):
    """Return a non-reversible bounded correlation token."""
    return hashlib.sha256("\0".join(values).encode("utf-8")).hexdigest()[:32]


def _canonical_entries(roster, snapshot_module, host_slug):
    """Build (display_name, record) pairs for the active host slug."""
    return [
        (snapshot_module.buzz_display_name(record, host_slug), record)
        for record in roster["agents"]
    ]


def _nearest_candidate_hint(canonical_entries, display_name, host_slug):
    """Return a bounded diagnostic hint for a missing or ambiguous member name."""
    folded_to_canonical = {name.casefold(): name for name, _record in canonical_entries}
    close_folded = difflib.get_close_matches(
        display_name.casefold(), list(folded_to_canonical), n=3, cutoff=0.4
    )
    nearest = [folded_to_canonical[item] for item in close_folded]
    if nearest:
        return f" (nearest for host '{host_slug}': {', '.join(nearest)})"
    return f" (expected host slug '{host_slug}')"


def _select_agent_from_entries(canonical_entries, display_name, host_slug, case_insensitive=False):
    """Resolve one agent from host-qualified entries with optional unique casefold fallback."""
    matches = [record for name, record in canonical_entries if name == display_name]
    if not matches and case_insensitive:
        folded = display_name.casefold()
        matches = [record for name, record in canonical_entries if name.casefold() == folded]
    if len(matches) != 1:
        hint = _nearest_candidate_hint(canonical_entries, display_name, host_slug)
        raise RuntimeError(
            f"Buzz display name does not select exactly one canonical aidevops agent{hint}"
        )
    return matches[0]


def select_agent(roster, display_name, snapshot_module, host_slug):
    """Map Buzz presentation metadata to exactly one canonical roster entry."""
    return _select_agent_from_entries(
        _canonical_entries(roster, snapshot_module, host_slug),
        display_name,
        host_slug,
    )


def select_desktop_agent(roster, display_name, snapshot_module, host_slug):
    """Map Buzz Desktop member selection to one canonical roster entry (case-insensitive fallback)."""
    return _select_agent_from_entries(
        _canonical_entries(roster, snapshot_module, host_slug),
        display_name,
        host_slug,
        case_insensitive=True,
    )


def require_buzz_environment():
    """Validate the owner-only Buzz process evidence used to create an overlay."""
    display_name = os.environ.get("BUZZ_ACP_DISPLAY_NAME", "").strip()
    managed_instance = os.environ.get("BUZZ_MANAGED_AGENT", "").strip()
    start_nonce = os.environ.get("BUZZ_MANAGED_AGENT_START_NONCE", "").strip()
    relay_url = os.environ.get("BUZZ_RELAY_URL", "").strip()
    if not display_name or len(display_name) > 100:
        raise RuntimeError("BUZZ_ACP_DISPLAY_NAME is missing or invalid")
    if not managed_instance or len(managed_instance) > 300:
        raise RuntimeError("BUZZ_MANAGED_AGENT is missing or invalid")
    if not NONCE_PATTERN.fullmatch(start_nonce):
        raise RuntimeError("BUZZ_MANAGED_AGENT_START_NONCE is missing or invalid")
    if not relay_url.startswith(("wss://", "ws://")) or len(relay_url) > 2048:
        raise RuntimeError("BUZZ_RELAY_URL is missing or invalid")
    if os.environ.get("BUZZ_ACP_RESPOND_TO") != "owner-only":
        raise RuntimeError("Buzz agent is not restricted to owner-only messages")
    allowed = os.environ.get("BUZZ_ACP_ALLOWED_RESPOND_TO")
    if allowed and allowed != "owner-only":
        raise RuntimeError("Buzz build policy permits a wider response scope")
    return display_name, managed_instance, start_nonce, relay_url


def load_roster_and_snapshot(agents_dir):
    """Load the canonical roster and the snapshot naming module."""
    roster_module = load_module(
        "aidevops_agent_roster",
        ROSTER_SCRIPT,
        "canonical agent roster generator is unavailable",
    )
    snapshot_module = load_module(
        "aidevops_buzz_snapshot",
        SNAPSHOT_SCRIPT,
        "canonical Buzz snapshot generator is unavailable",
    )
    return roster_module.build_roster(agents_dir), snapshot_module


def require_output_dir(output_dir):
    """Reject a missing or redirected private output directory."""
    if output_dir.is_symlink() or not output_dir.is_dir():
        raise RuntimeError("runtime output directory must be a non-symlink directory")


def prepare_runtime(agents_dir, output_dir):
    """Create private roster/context inputs for one trusted ACP process."""
    require_output_dir(output_dir)
    display_name, managed_instance, start_nonce, relay_url = require_buzz_environment()
    roster, snapshot_module = load_roster_and_snapshot(agents_dir)
    host_slug = snapshot_module.resolve_host_slug()
    agent = select_agent(roster, display_name, snapshot_module, host_slug)
    if os.environ.get("BUZZ_ACP_SYSTEM_PROMPT") != snapshot_module.member_system_prompt(agent):
        raise RuntimeError("Buzz agent source pointer or digest does not match the canonical roster")
    scope = hash_ref(
        managed_instance,
        start_nonce,
        display_name,
        relay_url,
        secrets.token_hex(16),
    )
    owner = os.environ.get("BUZZ_ACP_AGENT_OWNER", "buzz-owner")
    write_runtime_inputs(
        output_dir, roster, (agent, host_slug), runtime_context(owner, scope, relay_url)
    )


def prepare_desktop_runtime(agents_dir, output_dir, display_name):
    """Prepare inputs for an agent the Buzz 0.7+ aidevops plugin launches.

    The plugin's harness kit admits only the owner's own or attested messages
    before a turn reaches the process, so no Buzz environment evidence is
    required here: the member is selected by its host-qualified display name,
    which also refuses a name made for another computer.
    """
    require_output_dir(output_dir)
    display_name = (display_name or "").strip()
    if not display_name or len(display_name) > 100:
        raise RuntimeError("aidevops member name is missing or invalid")
    roster, snapshot_module = load_roster_and_snapshot(agents_dir)
    host_slug = snapshot_module.resolve_host_slug()
    agent = select_desktop_agent(roster, display_name, snapshot_module, host_slug)
    canonical_display_name = snapshot_module.buzz_display_name(agent, host_slug)
    scope = hash_ref("buzz-desktop-plugin", canonical_display_name, secrets.token_hex(16))
    write_runtime_inputs(
        output_dir,
        roster,
        (agent, host_slug),
        runtime_context("buzz-owner", scope, "buzz-desktop"),
    )


def runtime_context(owner, scope, relay_url):
    """Return the bounded, non-reversible context one launch reads."""
    return {
        "actor_ref": f"actor:{hash_ref(owner, scope)}",
        "app_team_ref": "app-team:ai-devops",
        "community_ref": f"community:{hash_ref(relay_url)}",
        "conversation_ref": f"conversation:buzz-runtime-{scope}",
        "correlation_ref": f"correlation:buzz-runtime-{scope}",
        "provider_ref": "provider:buzz",
        "trust_ref": "trust:buzz-owner-only",
    }


def write_runtime_inputs(output_dir, roster, selection, context):
    """Write the private roster, context and selection files one launch reads.

    ``selection`` is the ``(agent, host_slug)`` pair from ``select_agent``.
    """
    agent, host_slug = selection
    atomic_write(output_dir / "roster.json", canonical_payload(roster))
    atomic_write(output_dir / "context.json", canonical_payload(context))
    atomic_write(output_dir / "agent-id.txt", f"{agent['agent_id']}\n".encode("utf-8"))
    atomic_write(output_dir / "host-slug.txt", f"{host_slug}\n".encode("utf-8"))
