#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Marcus Quinn
"""Fail-closed predicate for a signed secondary_images bump (GH#42909).

A multi-image package may pin an independently released secondary upstream
image. When one open trusted finding names a repository declared in the signed
policy, only the package patch version, the matching FROM tag and its
registry-proven digest, check-file version tokens and changelog additions may
change. `host` is cloudron_routine_bump, which supplies its shared helpers.
"""

from cloudron_manifest_fields import canonical
from cloudron_release_identity import (
    FROM_REF, IMAGE_DIGEST, from_refs, normalize_image, require, secondary_images,
)


def secondary_from_ok(texts, entry, tags, proven):
    """Only the matching FROM tag and digest may change; every other byte is identical.

    The new digest must equal the registry digest resolved for the new tag, never PR content.
    """
    base_text, head_text = texts
    old_tag, new_tag = tags
    old_refs, new_refs = from_refs(base_text), from_refs(head_text)
    if len(old_refs) != len(new_refs):
        return False
    state = {"index": 0, "changed": 0}

    def swap(match):
        old_ref, old_digest = old_refs[state["index"]]
        new_ref, new_digest = new_refs[state["index"]]
        state["index"] += 1
        if (old_ref, old_digest) == (new_ref, new_digest):
            return match.group(0)
        image, _, tag = old_ref.rpartition(":")
        # aidevops:trust-boundary — only the signed image's tag and the registry-proven digest may move.
        if (normalize_image(old_ref) != entry["image"] or tag != old_tag or new_ref != image + ":" + new_tag
                or proven.get(new_ref) != new_digest):
            return match.group(0)
        state["changed"] += 1
        return match.group(0).replace(old_ref + "@" + old_digest, new_ref + "@" + new_digest)

    expected = FROM_REF.sub(swap, base_text)
    return state["changed"] > 0 and expected == head_text


def declared_entry(doc, policy):
    finding = doc.get("finding_secondary")
    require(isinstance(finding, dict) and set(finding) == {"repository", "version"}, "malformed secondary finding")
    entries = [item for item in secondary_images(policy) if item["repository"] == finding["repository"]]
    require(len(entries) == 1, "secondary image is not declared in the signed policy")
    return entries[0], finding["version"]


def changed_names(doc, classes, host, verify_file=None, baseline_file=None):
    changelogs, pinned, checks = (classes[key] for key in host.POLICY_FILE_CLASSES)
    files = doc.get("files")
    require(isinstance(files, list) and 0 < len(files) <= host.MAX_FILES, "changed file list is empty or too large")
    names = []
    for item in files:
        require(isinstance(item, dict) and isinstance(item.get("filename"), str), "malformed changed file entry")
        name = item["filename"]
        # aidevops:trust-boundary — only in-place edits of declared files qualify.
        require(item.get("status") == "modified" and "previous_filename" not in item,
                name + ": only in-place modifications qualify")
        # aidevops:trust-boundary — the companion verifier needs companion proof, never generic substitution.
        require(name != verify_file, name + ": companion verify file must stay unchanged on a secondary bump")
        require(name in (host.MANIFEST, baseline_file) or name in changelogs | pinned | checks,
                name + ": outside the standing policy")
        names.append(name)
    require(len(set(names)) == len(names) and host.MANIFEST in names, "the manifest must change exactly once")
    return files, names


def package_versions(contents, host):
    base = host.decode_json(host.file_text(contents, host.MANIFEST, "base"))
    head = host.decode_json(host.file_text(contents, host.MANIFEST, "head"))
    require(isinstance(base, dict) and isinstance(head, dict), "manifest must be an object")
    old = host.version_tuple(base.get("version"), host.PACKAGE_VERSION, "base package version")
    new = host.version_tuple(head.get("version"), host.PACKAGE_VERSION, "head package version")
    require(new == (old[0], old[1], old[2] + 1), "package version must be a patch increment")
    # aidevops:trust-boundary — nothing else in the manifest changes, upstreamVersion included.
    # Type-exact: Python treats True == 1, canonical JSON does not.
    require(canonical({k: v for k, v in base.items() if k != "version"})
            == canonical({k: v for k, v in head.items() if k != "version"}),
            "secondary bump may change only the package version in the manifest")
    return base["version"], head["version"]


def registry_proof(doc, entry):
    proof = doc.get("pin_proof")
    secondary = proof.get("secondary") if isinstance(proof, dict) else None
    require(isinstance(secondary, dict) and secondary.get("repository") == entry["repository"]
            and isinstance(secondary.get("registry"), dict), "secondary registry proof is missing")
    registry = secondary["registry"]
    require(all(isinstance(k, str) and isinstance(v, str) and IMAGE_DIGEST.fullmatch(v) is not None
                for k, v in registry.items()), "secondary registry proof is invalid")
    return registry


def base_secondary_tag(contents, names, classes, entry, host):
    """The single old tag of the declared image in the changed pinned files."""
    found = set()
    for name in names:
        if name in classes["pinned_files"]:
            for ref, _ in from_refs(host.file_text(contents, name, "base")):
                if normalize_image(ref) == entry["image"]:
                    found.add(ref.rpartition(":")[2])
    require(len(found) == 1, "changed pinned files must reference exactly one secondary image tag")
    tag = found.pop()
    require(tag.startswith(entry["tag_prefix"]), "base tag lacks the signed prefix")
    return tag


def check_versions(old, new, entry, host):
    old_tuple = host.version_tuple(old, host.PACKAGE_VERSION, "base secondary version")
    new_tuple = host.version_tuple(new, host.PACKAGE_VERSION, "secondary finding version")
    require(new_tuple > old_tuple, "secondary version must increase")
    require(new_tuple[0] == old_tuple[0], "a major secondary bump needs a per-release signature")
    require(old_tuple[0] > 0 or new_tuple[1] == old_tuple[1] or entry["zero_minor"],
            "a 0.x minor secondary bump needs a per-release signature")


def check_changed_files(files, ctx, host):
    """Each changed file class obeys its own narrow rule; a changelog entry is required."""
    classes, contents, entry, tags, registry, mapping, pattern = ctx
    changelog_changed = False
    for item in files:
        name = item["filename"]
        if name in classes["changelog_files"]:
            additions, deletions = item.get("additions"), item.get("deletions")
            require(isinstance(additions, int) and isinstance(deletions, int) and additions > 0 and deletions == 0,
                    name + ": changelog edits must only add lines")
            changelog_changed = True
        elif name in classes["pinned_files"]:
            texts = (host.file_text(contents, name, "base"), host.file_text(contents, name, "head"))
            require(secondary_from_ok(texts, entry, tags, registry),
                    name + ": pinned file changes beyond the proven secondary image pin")
        elif name in classes["check_files"]:
            host.check_file_changes(name, host.file_text(contents, name, "base"),
                                    host.file_text(contents, name, "head"), mapping, pattern)
    require(changelog_changed, "a changelog entry is required")


def check_secondary_bump(doc, policy, classes, host):
    """A signed secondary_images entry authorizes an independent image bump (package patch only)."""
    entry, new_secondary = declared_entry(doc, policy)
    classes = dict(zip(host.POLICY_FILE_CLASSES, (classes[key] for key in host.POLICY_FILE_CLASSES), strict=True))
    verify_file = host.companion_verify_file(policy, classes["changelog_files"] | classes["pinned_files"])
    files, names = changed_names(doc, classes, host, verify_file)
    contents = doc.get("contents")
    old_version, new_version = package_versions(contents, host)
    registry = registry_proof(doc, entry)
    old_tag = base_secondary_tag(contents, names, classes, entry, host)
    old_secondary = old_tag[len(entry["tag_prefix"]):]
    check_versions(old_secondary, new_secondary, entry, host)
    # Substitution is single-pass, so only a shared source token is ambiguous.
    require(old_version != old_secondary, "package and secondary versions are ambiguous")
    ctx = (classes, contents, entry, (old_tag, entry["tag_prefix"] + new_secondary), registry,
           {old_version: new_version, old_secondary: new_secondary}, host.insertion_pattern(policy))
    check_changed_files(files, ctx, host)
    return True
