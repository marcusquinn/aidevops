#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Marcus Quinn
"""Fail-closed predicate: is a Cloudron package PR a routine upstream bump?

A signed standing release policy (GH#37697) authorizes only this narrow change
class. The caller fetches every input; this module performs no I/O besides
stdin/stdout, so its decision is reproducible from the recorded document.

stdin JSON:
  policy            signed standing-policy object (schema 1)
  finding_upstream  X.Y.Z or full SHA from the trusted upstream monitor finding
  upstream_proof    resolved base/head SHAs, repository, status and merge base
                    from the caller's upstream commit/compare API reads
  release_proof     semver policies with release_identity only: upstream repository,
                    peeled old/new release commits, compare status and the new
                     release's published image digests (images asset, optional)
  pin_proof         registry_images: {"<image>:<tag>": digest} resolved from the
                     registry; release_checksum: upstream repository, asset, file,
                     version and the sha256 listed for that file
  finding_secondary {repository, version} from a trusted secondary-upstream finding
                    (policy secondary_images, GH#42909); pin_proof.secondary carries
                    the registry digests of the new image tag
  files             GitHub compare entries for main...<exact head>
  contents          {path: {base: base64, head: base64}} for the manifest and
                    every changed pinned or check file (merge-base and exact head)

Prints ROUTINE_BUMP and exits 0, or prints NOT_ROUTINE: <reason> and exits 1.

Tag-monitored packages (including Buzz) must pin strict X.Y.Z, not a main-build
suffix: a tag finding cannot prove which main build was packaged. Migrating an
existing X.Y.Z-main.<sha> pin to a tag requires one per-release signature; later
strict-tag bumps use the unchanged semver policy and its major/0.x boundaries.
"""

import argparse
import base64
import binascii
import difflib
import json
import re
import sys

from cloudron_release_identity import (
    COMMIT_VERSION, FULL_COMMIT, IMAGE_DIGEST, UPSTREAM_REPO, NotRoutine,
    from_refs, normalize_image, secondary_images, validate_pin_fields,
    pin_policy, validate_pins_request, catalog_baseline_file, check_catalog_baseline,
    release_identity, require, substitute_versions,
)
from cloudron_companion_image import companion_proof, companion_verify_file, companion_pinned_changes_ok
from cloudron_manifest_fields import check_manifest_fields, commit_license_mapping

MANIFEST = "CloudronManifest.json"
POLICY_KIND = "cloudron-standing-upstream-release"
POLICY_FILE_CLASSES = ("changelog_files", "pinned_files", "check_files")
MAX_FILES = 20
MAX_PATTERN = 500
# Patterns are applied with fullmatch, so a trailing newline never qualifies.
PACKAGE_VERSION = re.compile(r"(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)")
UPSTREAM_VERSION = re.compile(r"v?(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)")
REPO_PATH = re.compile(r"[A-Za-z0-9_.-]+(?:/[A-Za-z0-9_.-]+)*")
# Characters Python treats as line breaks (or that hide content) but a shell
# reads as ordinary bytes; a check file containing any of them is not routine.
CHECK_FILE_HIDDEN = re.compile("[\x00\r\x0b\x0c\x1c-\x1e\x85\u2028\u2029]")
# An inserted line after one of these would join the previous command.
CONTINUATION = ("\\", "&&", "||", "|")


def unique_object(pairs):
    result = {}
    for key, value in pairs:
        require(key not in result, "duplicate JSON key")
        result[key] = value
    return result


def decode_json(text):
    try:
        return json.loads(text, object_pairs_hook=unique_object)
    except (ValueError, RecursionError) as error:
        raise NotRoutine("malformed JSON") from error


def version_tuple(value, pattern, label):
    require(isinstance(value, str), label + " must be a string")
    match = pattern.fullmatch(value)
    require(match is not None, label + " must be X.Y.Z")
    return tuple(int(part) for part in match.groups())


def policy_paths(policy, key):
    values = policy.get(key)
    require(isinstance(values, list) and len(values) <= MAX_FILES, "policy " + key + " must be a short list")
    for value in values:
        # aidevops:trust-boundary — only plain repository-relative paths; the
        # manifest has its own fixed rule and can never join a looser class.
        require(isinstance(value, str) and REPO_PATH.fullmatch(value) is not None
                and ".." not in value.split("/") and value != MANIFEST,
                "policy " + key + " contains an invalid path")
    require(len(set(values)) == len(values), "policy " + key + " contains duplicates")
    return set(values)


def file_text(contents, path, side):
    entry = contents.get(path) if isinstance(contents, dict) else None
    require(isinstance(entry, dict) and isinstance(entry.get(side), str), path + ": missing " + side + " content")
    try:
        raw = base64.b64decode("".join(entry[side].split()), validate=True)
        return raw.decode("utf-8")
    except (binascii.Error, ValueError) as error:
        raise NotRoutine(path + ": undecodable " + side + " content") from error


def check_upstream(doc, policy, old_up, new_up):
    mode = policy.get("upstream_mode", "semver")
    require(mode in ("semver", "commits"), "unsupported upstream mode")
    # aidevops:trust-boundary — only this explicit signed opt-in relaxes 0.x minors.
    require("zero_minor" not in policy or policy["zero_minor"] == "routine",
            "unsupported zero_minor policy value")
    require("zero_minor" not in policy or mode == "semver",
            "zero_minor requires semver upstream mode")
    finding = doc.get("finding_upstream")
    if mode == "commits":
        upstream = policy.get("upstream_repository")
        require(isinstance(upstream, str) and UPSTREAM_REPO.fullmatch(upstream) is not None,
                "commit policy needs an upstream repository")
        for value in (old_up, new_up):
            require(isinstance(value, str) and COMMIT_VERSION.fullmatch(value) is not None,
                    "commit upstreamVersion must be a SHA prefix of 7 to 40 characters")
        require(isinstance(finding, str) and FULL_COMMIT.fullmatch(finding) is not None,
                "commit finding must be a full SHA")
        require(finding.startswith(new_up.lower()), "upstreamVersion must equal the monitor finding")
        proof = doc.get("upstream_proof")
        require(isinstance(proof, dict) and proof.get("repository") == upstream,
                "upstream proof repository mismatch")
        base = proof.get("base")
        require(isinstance(base, str) and FULL_COMMIT.fullmatch(base) is not None
                and base.startswith(old_up.lower()) and proof.get("head") == finding,
                "upstream proof commit mismatch")
        # aidevops:trust-boundary — commits have no major-version boundary;
        # only strict ancestry, never timestamps or lexical SHA order, proves progress.
        require(base != finding and proof.get("status") == "ahead"
                and proof.get("merge_base") == base, "upstream commits must be strictly ahead")
        return
    new_tuple = version_tuple(new_up, UPSTREAM_VERSION, "head upstreamVersion")
    old_tuple = version_tuple(old_up, UPSTREAM_VERSION, "base upstreamVersion")
    require(new_tuple > old_tuple, "upstreamVersion must increase")
    require(new_tuple[0] == old_tuple[0], "a major upstream bump needs a per-release signature")
    require(old_tuple[0] > 0 or new_tuple[1] == old_tuple[1] or policy.get("zero_minor") == "routine",
            "a 0.x minor upstream bump needs a per-release signature")
    version_tuple(finding, PACKAGE_VERSION, "finding upstream version")
    require(new_up.lstrip("v") == finding, "upstreamVersion must equal the monitor finding")


def insertion_pattern(policy):
    value = policy.get("check_insertion_pattern")
    if value is None:
        return None
    require(isinstance(value, str) and 0 < len(value) <= MAX_PATTERN, "policy check_insertion_pattern is invalid")
    try:
        return re.compile(value)
    except re.error as error:
        raise NotRoutine("policy check_insertion_pattern does not compile") from error


def check_file_changes(name, base_text, head_text, mapping, pattern):
    """Existing lines may change only by version substitution; new lines must
    fully match the signed insertion pattern (none are allowed without one)."""
    # aidevops:trust-boundary — compare physical lines exactly as a shell reads
    # them; str.splitlines() would hide a joined line behind a Unicode break.
    require(CHECK_FILE_HIDDEN.search(base_text) is None and CHECK_FILE_HIDDEN.search(head_text) is None,
            name + ": check file contains hidden line-break or control characters")
    require(head_text != base_text, name + ": check file is unchanged")
    expected = substitute_versions(base_text, mapping).split("\n")
    actual = head_text.split("\n")
    matcher = difflib.SequenceMatcher(None, expected, actual, autojunk=False)
    for tag, base_start, _, start, end in matcher.get_opcodes():
        if tag == "equal":
            continue
        # aidevops:trust-boundary — check files decide the preflight verdict;
        # removing or rewriting an existing line could weaken it.
        require(tag == "insert", name + ": check file changes beyond version substitution and insertions")
        require(base_start == 0 or not expected[base_start - 1].rstrip().endswith(CONTINUATION),
                name + ": insertion after a continued line")
        for line in actual[start:end]:
            require(pattern is not None and pattern.fullmatch(line) is not None,
                    name + ": inserted line does not match the signed insertion pattern")


def secondary_tag_version(tag, entry, label):
    prefix = entry["tag_prefix"]
    require(isinstance(tag, str) and tag.startswith(prefix), label + " tag lacks the signed prefix")
    return tag[len(prefix):]


def secondary_changed_names(doc, changelogs, pinned, checks):
    files = doc.get("files")
    require(isinstance(files, list) and 0 < len(files) <= MAX_FILES, "changed file list is empty or too large")
    names = []
    for item in files:
        require(isinstance(item, dict) and isinstance(item.get("filename"), str), "malformed changed file entry")
        name = item["filename"]
        # aidevops:trust-boundary — only in-place edits of declared files qualify.
        require(item.get("status") == "modified" and "previous_filename" not in item, name + ": only in-place modifications qualify")
        require(name == MANIFEST or name in changelogs | pinned | checks, name + ": outside the standing policy")
        names.append(name)
    require(len(set(names)) == len(names) and MANIFEST in names, "the manifest must change exactly once")
    return files, names


def secondary_manifest_versions(contents):
    base_manifest = decode_json(file_text(contents, MANIFEST, "base"))
    head_manifest = decode_json(file_text(contents, MANIFEST, "head"))
    require(isinstance(base_manifest, dict) and isinstance(head_manifest, dict), "manifest must be an object")
    old_version, new_version = base_manifest.get("version"), head_manifest.get("version")
    old_tuple = version_tuple(old_version, PACKAGE_VERSION, "base package version")
    new_tuple = version_tuple(new_version, PACKAGE_VERSION, "head package version")
    require(new_tuple == (old_tuple[0], old_tuple[1], old_tuple[2] + 1), "package version must be a patch increment")
    # aidevops:trust-boundary — a secondary bump changes nothing else in the manifest, upstreamVersion included.
    require({k: v for k, v in base_manifest.items() if k != "version"} == {k: v for k, v in head_manifest.items() if k != "version"},
            "secondary bump may change only the package version in the manifest")
    return old_version, new_version


def secondary_registry_proof(doc, entry):
    proof = doc.get("pin_proof")
    secondary = proof.get("secondary") if isinstance(proof, dict) else None
    require(isinstance(secondary, dict) and secondary.get("repository") == entry["repository"]
            and isinstance(secondary.get("registry"), dict), "secondary registry proof is missing")
    registry = secondary["registry"]
    require(all(isinstance(k, str) and matches_digest(v) for k, v in registry.items()), "secondary registry proof is invalid")
    return registry


def secondary_base_version(names, pinned, contents, entry):
    old_secondary = None
    old_tag = None
    for name in names:
        if name not in pinned:
            continue
        for ref, _ in from_refs(file_text(contents, name, "base")):
            if normalize_image(ref) == entry["image"]:
                tag = ref.rpartition(":")[2]
                found = secondary_tag_version(tag, entry, "base")
                require(old_secondary in (None, found), "multiple secondary image versions in the base")
                old_secondary, old_tag = found, tag
    require(old_secondary is not None, "no changed pinned file references the secondary image")
    return old_secondary, old_tag


def check_secondary_increase(old_secondary, new_secondary, entry):
    old_tuple_sec = version_tuple(old_secondary, PACKAGE_VERSION, "base secondary version")
    new_tuple_sec = tuple(int(part) for part in new_secondary.split("."))
    require(new_tuple_sec > old_tuple_sec, "secondary version must increase")
    require(new_tuple_sec[0] == old_tuple_sec[0], "a major secondary bump needs a per-release signature")
    require(old_tuple_sec[0] > 0 or new_tuple_sec[1] == old_tuple_sec[1] or entry["zero_minor"],
            "a 0.x minor secondary bump needs a per-release signature")


def check_secondary(doc, policy, classes):
    """A signed secondary_images entry authorizes an independent image bump (package patch only)."""
    from cloudron_pinned_changes import secondary_from_ok
    finding = doc.get("finding_secondary")
    require(isinstance(finding, dict) and set(finding) == {"repository", "version"}, "malformed secondary finding")
    entries = [item for item in secondary_images(policy) if item["repository"] == finding["repository"]]
    require(len(entries) == 1, "secondary image is not declared in the signed policy")
    entry = entries[0]
    changelogs, pinned, checks = (classes[key] for key in POLICY_FILE_CLASSES)
    files, names = secondary_changed_names(doc, changelogs, pinned, checks)
    contents = doc.get("contents")
    old_version, new_version = secondary_manifest_versions(contents)
    new_secondary = finding["version"]
    version_tuple(new_secondary, PACKAGE_VERSION, "secondary finding version")
    registry = secondary_registry_proof(doc, entry)
    old_secondary, old_tag = secondary_base_version(names, pinned, contents, entry)
    check_secondary_increase(old_secondary, new_secondary, entry)
    new_tag = entry["tag_prefix"] + new_secondary
    require(old_secondary not in (old_version, new_version) and new_secondary not in (old_version, new_version),
            "package and secondary versions are ambiguous")
    mapping = {old_version: new_version, old_secondary: new_secondary}
    check_pattern = insertion_pattern(policy)
    changelog_changed = False
    for item in files:
        name = item["filename"]
        if name in changelogs:
            additions, deletions = item.get("additions"), item.get("deletions")
            require(isinstance(additions, int) and isinstance(deletions, int) and additions > 0 and deletions == 0,
                    name + ": changelog edits must only add lines")
            changelog_changed = True
        elif name in pinned:
            require(secondary_from_ok(file_text(contents, name, "base"), file_text(contents, name, "head"),
                                      entry, old_tag, new_tag, registry),
                    name + ": pinned file changes beyond the proven secondary image pin")
        elif name in checks:
            check_file_changes(name, file_text(contents, name, "base"), file_text(contents, name, "head"),
                               mapping, check_pattern)
    require(changelog_changed, "a changelog entry is required")
    return True


def matches_digest(value):
    return isinstance(value, str) and IMAGE_DIGEST.fullmatch(value) is not None


def check(doc, repository):
    require(isinstance(doc, dict), "input must be an object")
    policy = doc.get("policy")
    require(isinstance(policy, dict) and policy.get("schema") == 1 and policy.get("kind") == POLICY_KIND
            and policy.get("repository") == repository, "policy identity does not match this repository")
    classes = {key: policy_paths(policy, key) for key in POLICY_FILE_CLASSES}
    changelogs, pinned, checks = (classes[key] for key in POLICY_FILE_CLASSES)
    require(not (changelogs & pinned or changelogs & checks or pinned & checks), "policy file classes overlap")
    if doc.get("finding_secondary") is not None:
        validate_pin_fields(policy)
        return check_secondary(doc, policy, classes)
    verify_file = companion_verify_file(policy, changelogs | pinned)
    baseline_file = catalog_baseline_file(policy)
    # Companion verification is byte-exact, never generic version substitution.
    checks = checks - {verify_file}
    check_pattern = insertion_pattern(policy)

    files = doc.get("files")
    require(isinstance(files, list) and 0 < len(files) <= MAX_FILES, "changed file list is empty or too large")
    names = []
    for entry in files:
        require(isinstance(entry, dict) and isinstance(entry.get("filename"), str), "malformed changed file entry")
        name = entry["filename"]
        # aidevops:trust-boundary — added, removed, renamed or copied files can
        # introduce new build inputs; only in-place edits of named files qualify.
        require(entry.get("status") == "modified" and "previous_filename" not in entry,
                name + ": only in-place modifications qualify")
        require(name in (MANIFEST, verify_file, baseline_file) or name in changelogs | pinned | checks, name + ": outside the standing policy")
        names.append(name)
    require(len(set(names)) == len(names), "duplicate changed file entries")
    require(MANIFEST in names, "the manifest must change")

    contents = doc.get("contents")
    base_manifest = decode_json(file_text(contents, MANIFEST, "base"))
    head_manifest = decode_json(file_text(contents, MANIFEST, "head"))
    require(isinstance(base_manifest, dict) and isinstance(head_manifest, dict), "manifest must be an object")
    old_version, new_version = base_manifest.get("version"), head_manifest.get("version")
    old_up, new_up = base_manifest.get("upstreamVersion"), head_manifest.get("upstreamVersion")
    old_tuple = version_tuple(old_version, PACKAGE_VERSION, "base package version")
    new_tuple = version_tuple(new_version, PACKAGE_VERSION, "head package version")
    require(new_tuple == (old_tuple[0], old_tuple[1], old_tuple[2] + 1), "package version must be a patch increment")
    if baseline_file in names:
        check_catalog_baseline(doc, baseline_file, old_version, file_text)
    check_upstream(doc, policy, old_up, new_up)
    pins = pin_policy(doc, policy)
    identity = release_identity(doc, policy)
    companion = companion_proof(doc, policy, contents, file_text, new_up)
    require(pins["checksum"] is None or pins["version"] == new_up.lstrip("v"),
            "release_checksum: proof is not for the new upstream version")
    require(old_up != old_version, "package and upstream versions are ambiguous")
    check_manifest_fields(base_manifest, head_manifest, identity, pins, commit_license_mapping(doc, policy))

    # Shipped build inputs may change only the upstream version; an equal
    # package-version token there could be an unrelated dependency pin.
    # Candidate mappings: the manifest version substitution, plus the proven
    # full-SHA substitution. When their source keys coincide both stay valid.
    pinned_mappings = [{old_up: new_up}]
    if policy.get("upstream_mode", "semver") == "commits":
        proof = doc["upstream_proof"]
        pinned_mappings = [{**{old_up: new_up}, **{proof["base"]: proof["head"]}},
                           {**{proof["base"]: proof["head"]}, **{old_up: new_up}}]
    if identity:
        pinned_mappings = [{**{old_up: new_up}, **identity["commits"]}, {**identity["commits"], **{old_up: new_up}}]
    mapping = {old_up: new_up, old_version: new_version}
    changelog_changed = False
    for entry in files:
        name = entry["filename"]
        if name in changelogs:
            additions, deletions = entry.get("additions"), entry.get("deletions")
            require(isinstance(additions, int) and isinstance(deletions, int) and additions > 0 and deletions == 0,
                    name + ": changelog edits must only add lines")
            changelog_changed = True
        elif name in pinned:
            base_text, head_text = file_text(contents, name, "base"), file_text(contents, name, "head")
            # aidevops:trust-boundary — shipped build inputs may change only by
            # replacing the old upstream version with the new one.
            require(companion_pinned_changes_ok((name, base_text, head_text), companion, identity, pins,
                                                 (pinned_mappings, [{old_up: new_up}])),
                    name + ": pinned file changes beyond version substitution")
        elif name in checks:
            check_file_changes(name, file_text(contents, name, "base"), file_text(contents, name, "head"),
                               mapping, check_pattern)
    require(changelog_changed, "a changelog entry is required")
    return True


def main():
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--repository", required=True)
    parser.add_argument("--validate-pins", action="store_true",
                        help="validate a pins-mode policy-request JSON object from stdin instead of a bump")
    args = parser.parse_args()
    try:
        if args.validate_pins:
            validate_pins_request(decode_json(sys.stdin.read()))
        else:
            check(decode_json(sys.stdin.read()), args.repository)
    except NotRoutine as error:
        print("NOT_ROUTINE: " + str(error))
        return 1
    print("ROUTINE_BUMP")
    return 0


if __name__ == "__main__":
    sys.exit(main())
