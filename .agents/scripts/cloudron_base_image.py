#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Marcus Quinn
"""Fail-closed predicate for a signed base_image_updates bump (GH#43601).

A policy with `base_image_updates: true` lets one open trusted
`compatibility-<checksum>` monitor finding authorize a same-major
`cloudron/base` pin refresh. The target pin comes from the framework constant
(CLOUDRON_PINNED_BASE_IMAGE) and its digest is resolved from the registry by the
caller, never read from PR content. Only the package patch version, the matching
FROM tag and digest, check-file version tokens and changelog additions change.
`host` is cloudron_routine_bump, which supplies its shared helpers.
"""

import re

from cloudron_release_identity import IMAGE_DIGEST, from_refs, normalize_image, require
from cloudron_secondary_image import (
    base_secondary_tag, changed_names, check_changed_files, check_versions, package_versions,
)

BASE_IMAGE = "docker.io/cloudron/base"
PINNED = re.compile(r"(cloudron/base):([0-9]+\.[0-9]+\.[0-9]+)@(sha256:[a-f0-9]{64})")


def base_image_target(doc):
    """Return (new tag, proven registry map) from the caller's framework-pin proof."""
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
    return tag, {ref: digest}


def final_stage_only(files, classes, contents, host):
    """Only the final FROM of a changed pinned file may move; earlier stages stay identical."""
    for item in files:
        name = item["filename"]
        if name in classes["pinned_files"]:
            old_refs = from_refs(host.file_text(contents, name, "base"))
            new_refs = from_refs(host.file_text(contents, name, "head"))
            # aidevops:trust-boundary — a bump outside the final stage is outside the signed scope.
            require(len(old_refs) == len(new_refs) and old_refs[:-1] == new_refs[:-1],
                    name + ": only the final FROM stage may change")


def check_base_image_bump(doc, policy, classes, host):
    """A signed base_image_updates opt-in authorizes a same-major cloudron/base refresh."""
    # aidevops:trust-boundary — only the explicit signed opt-in enables this class.
    require(policy.get("base_image_updates") is True, "policy does not opt in to base image updates")
    new_tag, registry = base_image_target(doc)
    classes = dict(zip(host.POLICY_FILE_CLASSES, (classes[key] for key in host.POLICY_FILE_CLASSES), strict=True))
    verify_file = host.companion_verify_file(policy, classes["changelog_files"] | classes["pinned_files"])
    files, names = changed_names(doc, classes, host, verify_file)
    contents = doc.get("contents")
    old_version, new_version = package_versions(contents, host)
    entry = {"repository": "cloudron/base", "image": BASE_IMAGE, "tag_prefix": "", "zero_minor": True}
    old_tag = base_secondary_tag(contents, names, classes, entry, host)
    # aidevops:trust-boundary — a major base transition needs a per-release signature.
    check_versions(old_tag, new_tag, entry, host)
    require(old_version != old_tag, "package and base versions are ambiguous")
    require(normalize_image("cloudron/base:" + new_tag) == BASE_IMAGE, "base image pin is invalid")
    ctx = (classes, contents, entry, (old_tag, new_tag), registry,
           {old_version: new_version, old_tag: new_tag}, host.insertion_pattern(policy))
    final_stage_only(files, classes, contents, host)
    check_changed_files(files, ctx, host)
    return True
