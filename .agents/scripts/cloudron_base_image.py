#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Marcus Quinn
"""Fail-closed predicate for a signed base_image_updates bump (GH#43601, GH#43606).

A policy with `base_image_updates: true` lets one open trusted
`compatibility-<checksum>` monitor finding naming `CLOUDRON_PINNED_BASE_IMAGE`
authorize a same-major `cloudron/base` pin refresh. The target pin comes from
the framework constant and its digest is resolved from the registry by the
caller, never read from PR content. Only the package patch version, the final
FROM tag and digest, check-file version/base/digest tokens, optional verified
`catalog_baseline.file` append, and changelog additions may change. `host` is
cloudron_routine_bump, which supplies its shared helpers.
"""

import re

from cloudron_release_identity import (
    IMAGE_DIGEST, catalog_baseline_file, check_catalog_baseline, from_refs, normalize_image, require,
)
from cloudron_secondary_image import (
    changed_names, check_changed_files, check_versions, package_versions,
)

BASE_IMAGE = "docker.io/cloudron/base"
PINNED = re.compile(r"(cloudron/base):([0-9]+\.[0-9]+\.[0-9]+)@(sha256:[a-f0-9]{64})")
ANY_FROM = re.compile(r"(?im)^FROM[ \t]+(?:--[^ \t]+[ \t]+)*([^ \t\r\n]+)")


def base_image_target(doc):
    """Return (new tag, new digest, proven registry map) from the caller's framework-pin proof."""
    proof = doc.get("pin_proof")
    entry = proof.get("base_image") if isinstance(proof, dict) else None
    require(isinstance(entry, dict) and isinstance(entry.get("pinned"), str)
            and isinstance(entry.get("registry"), dict), "base image proof is missing")
    match = PINNED.fullmatch(entry["pinned"])
    require(match is not None, "base image pin is invalid")
    image, tag, digest = match.groups()
    ref = image + ":" + tag
    registry = entry["registry"]
    require(all(isinstance(k, str) and isinstance(v, str) and IMAGE_DIGEST.fullmatch(v) is not None
                for k, v in registry.items()), "base image registry proof is invalid")
    # aidevops:trust-boundary — the registry must resolve the framework pin to exactly its digest.
    require(registry.get(ref) == digest, "base image digest does not match the registry")
    return tag, digest, {ref: digest, "docker.io/" + ref: digest}


def base_from_pin(contents, names, classes, host):
    """The single old (tag, digest) of cloudron/base in the changed pinned files."""
    pinned_files = [name for name in names if name in classes["pinned_files"]]
    require(len(pinned_files) > 0, "a pinned file must update cloudron/base")
    found = set()
    for name in pinned_files:
        for ref, digest in from_refs(host.file_text(contents, name, "base")):
            if normalize_image(ref) == BASE_IMAGE:
                found.add((ref.rpartition(":")[2], digest))
    require(len(found) == 1, "changed pinned files must reference exactly one cloudron/base tag and digest")
    return found.pop()


def final_stage_only(files, classes, contents, host):
    """Only the final FROM of a changed pinned file may move, and it must pin cloudron/base."""
    for item in files:
        name = item["filename"]
        if name in classes["pinned_files"]:
            base_stages = ANY_FROM.findall(host.file_text(contents, name, "base"))
            head_stages = ANY_FROM.findall(host.file_text(contents, name, "head"))
            # aidevops:trust-boundary — every FROM stage (including unpinned) is checked;
            # only the final stage may move, and it must be a digest-pinned cloudron/base stage.
            require(len(base_stages) > 0 and len(base_stages) == len(head_stages)
                    and base_stages[:-1] == head_stages[:-1],
                    name + ": only the final FROM stage may change")
            final_base, final_head = base_stages[-1], head_stages[-1]
            require("@" in final_base and "@" in final_head,
                    name + ": final FROM stage must be digest-pinned")
            require(normalize_image(final_base.split("@", 1)[0]) == BASE_IMAGE
                    and normalize_image(final_head.split("@", 1)[0]) == BASE_IMAGE,
                    name + ": final FROM stage must pin cloudron/base")


def check_base_image_bump(doc, policy, classes, host):
    """A signed base_image_updates opt-in authorizes a same-major cloudron/base refresh."""
    # aidevops:trust-boundary — only the explicit signed opt-in enables this class.
    require(policy.get("base_image_updates") is True, "policy does not opt in to base image updates")
    new_tag, new_digest, registry = base_image_target(doc)
    classes = dict(zip(host.POLICY_FILE_CLASSES, (classes[key] for key in host.POLICY_FILE_CLASSES), strict=True))
    verify_file = host.companion_verify_file(policy, classes["changelog_files"] | classes["pinned_files"])
    baseline_file = catalog_baseline_file(policy)
    files, names = changed_names(doc, classes, host, verify_file, baseline_file)
    contents = doc.get("contents")
    old_version, new_version = package_versions(contents, host)
    if baseline_file in names:
        check_catalog_baseline(doc, baseline_file, old_version, host.file_text)
    entry = {"repository": "cloudron/base", "image": BASE_IMAGE, "tag_prefix": "", "zero_minor": False}
    old_tag, old_digest = base_from_pin(contents, names, classes, host)
    # aidevops:trust-boundary — a major base transition needs a per-release signature.
    check_versions(old_tag, new_tag, entry, host)
    require(old_digest != new_digest, "base image digest must change")
    require(old_version != old_tag, "package and base versions are ambiguous")
    require(normalize_image("cloudron/base:" + new_tag) == BASE_IMAGE, "base image pin is invalid")
    mapping = {old_version: new_version, old_tag: new_tag, old_digest: new_digest}
    ctx = (classes, contents, entry, (old_tag, new_tag), registry, mapping, host.insertion_pattern(policy))
    final_stage_only(files, classes, contents, host)
    check_changed_files(files, ctx, host)
    return True
