#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Marcus Quinn
"""Exercise the v2.4.6 Git protocol through the shipped shim, in disposable repositories."""

import hashlib
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import time

SHIM = Path(__file__).resolve().parents[1] / "git"
UPDATE = ["update-index", "--add", "--remove", "--replace", "-z", "--stdin"]
REMOVE = ["update-index", "--force-remove", "-z", "--stdin"]
TREE = ["write-tree"]
CONFIG = """[core]
    autocrlf = false
    longpaths = true
    symlinks = true
    fsmonitor = false
    untrackedCache = true
    splitIndex = false
[feature]
    manyFiles = true
[index]
    version = 4
    threads = true
"""


def contents(repo):
    return {p.relative_to(repo): (p.stat().st_ino, p.stat().st_mtime_ns, hashlib.sha256(p.read_bytes()).digest())
            for p in repo.rglob("*") if p.is_file()}


def exercise(root, git):
    work = root / "repo with spaces"
    work.mkdir()
    registry = root / "repos.json"
    registry.write_text(json.dumps({"initialized_repos": [{"path": str(work)}]}))
    env = {k: v for k, v in os.environ.items() if not k.startswith("GIT_")}
    env.update(AIDEVOPS_REPOS_FILE=str(registry), AIDEVOPS_REAL_GIT_BIN=git,
               HOME=str(root), XDG_DATA_HOME=str(root / "data"))
    key = hashlib.sha1(os.fsencode(work), usedforsecurity=False).hexdigest()
    store = root / "data/opencode/snapshot" / ("1" * 40) / key
    store.mkdir(parents=True)
    prefix = ["--git-dir", str(store), "--work-tree", str(work)]
    index = store / "index.opencode-1797095000000-123-abc123"
    selected = dict(env, GIT_INDEX_FILE=str(index))

    def native(*args):
        return subprocess.check_output([git, *args], cwd=work, env=env)

    def step(args, data=b"", environment=selected, *, blocked=False):
        result = subprocess.run([SHIM, *prefix, *args], input=data, env=environment,
                                cwd=work, capture_output=True, timeout=15)
        assert result.returncode == (42 if blocked else 0), (args, result.returncode, result.stderr)
        assert not list(store.glob(".capture-*"))
        return result.stdout.strip().decode()

    native("init", "-q")
    (work / "original").write_text("seed\n")
    native("add", "original")
    native(*prefix, "init", "-q")
    (store / "opencode.gitconfig").write_text(CONFIG)
    with (store / "config").open("a") as config:
        config.write("[include]\n\tpath = opencode.gitconfig\n")
    objects = store / "objects"
    real_objects = work / ".git/objects"
    alternate = objects / "info/alternates"
    alternate.write_text(f"{real_objects}\n")
    current = store / "index"
    shutil.copy2(work / ".git/index", current)
    trees = set()
    for mode in ("missing", "copy", "link"):
        if mode == "copy":
            shutil.copy2(current, index)
        if mode == "link":
            os.link(current, index)
        (work / "change").write_text(mode)
        before = contents(work)
        old = current.read_bytes()
        step(UPDATE, b"original\0change\0")
        assert old == current.read_bytes()
        tree = step(TREE)
        assert native(*prefix, "show", tree + ":change") == mode.encode()
        assert native(*prefix, "show", tree + ":original") == b"seed\n"
        trees.add(tree)
        os.replace(index, current)
        assert contents(work) == before, "checkout, canonical index or metadata changed"
    assert len(trees) == 3
    os.link(current, index)
    step(["update-index", "--no-split-index"])
    step(REMOVE, b"change\0")
    assert native(*prefix, "ls-tree", "--name-only", step(TREE)) == b"original\n"
    index.unlink()
    print("PASS shim: consecutive missing, copied and hardlinked temporary indexes, remove, write-tree")
    before = contents(work)
    for args in (["update-index"], UPDATE + ["--index-info"], TREE + ["--prefix=bad"]):
        step(args, blocked=True)
    for name, value in (("GIT_INDEX_FILE", work / ".git/index"), ("GIT_INDEX_FILE", store / "other"),
                        ("GIT_CONFIG", store / "config"), ("GIT_OBJECT_DIRECTORY", real_objects),
                        ("GIT_CONFIG_COUNT", "1"), ("GIT_TRACE", work / "trace")):
        step(UPDATE, environment=dict(selected, **{name: str(value)}), blocked=True)
    for link in (os.link, os.symlink):
        link(work / ".git/index", index)
        step(UPDATE, blocked=True)
        index.unlink()
    os.link(current, index)
    os.link(index, root / "outside")
    step(UPDATE, blocked=True)
    (root / "outside").unlink()
    index.unlink()
    lock = Path(str(index) + ".lock")
    lock.symlink_to(work / ".git/index")
    step(UPDATE, blocked=True)
    lock.unlink()
    native(*prefix, "config", "core.fsmonitor", "unexpected")
    step(UPDATE, blocked=True)
    native(*prefix, "config", "--unset", "core.fsmonitor")
    alternate.write_text(f"{root}\n")
    step(UPDATE, blocked=True)
    alternate.write_text(f"{real_objects}\n")
    hook = store / "hooks/post-index-change"
    hook.write_text("#!/bin/sh\nexit 1\n")
    hook.chmod(0o700)
    step(UPDATE, blocked=True)
    hook.unlink()
    real_index = work / ".git/index"
    real_index.rename(root / "saved-index")
    real_index.symlink_to(index)
    step(UPDATE, b"change\0", blocked=True)
    assert not index.exists()
    real_index.unlink()
    (root / "saved-index").rename(real_index)
    assert contents(work) == before
    print("PASS shim: rejects malformed operations, redirects, external aliases, hooks and config")
    # Hold Git at its actual stdin boundary, after it creates index.lock.
    (work / "change").write_text("unique concurrent edit")
    before = contents(work)
    with subprocess.Popen([SHIM, *prefix, *UPDATE], cwd=work, env=selected,
                          stdin=subprocess.PIPE, stderr=subprocess.PIPE) as process:
        for _ in range(500):
            if list(store.glob(".capture-*/index.lock")) or process.poll() is not None:
                break
            time.sleep(0.01)
        assert list(store.glob(".capture-*/index.lock")), "Git did not reach locked execution"
        saved = store / "saved"
        objects.rename(saved)
        objects.symlink_to(real_objects)
        try:
            _, err = process.communicate(b"change\0", timeout=10)
            assert process.returncode == 42, err
            assert contents(work) == before and not index.exists()
        finally:
            objects.unlink()
            saved.rename(objects)
    assert not list(store.glob(".capture-*"))
    print("PASS shim: post-check object-directory replacement denied; checkout byte-identical")
    for change in ("lock", "quarantine objects", "hook", "HEAD"):
        with subprocess.Popen([SHIM, *prefix, *UPDATE], cwd=work, env=selected,
                              stdin=subprocess.PIPE, stderr=subprocess.PIPE) as process:
            for _ in range(500):
                ready = list(store.glob(".capture-*/index.lock"))
                if ready or process.poll() is not None:
                    break
                time.sleep(0.01)
            assert ready, "missing Git lock"
            stage = ready[0].parent
            if change == "lock":
                lock.unlink()
                lock.write_bytes(b"competing writer")
            elif change == "quarantine objects":
                (stage / "objects").rename(stage / "originals")
                (stage / "objects").symlink_to(real_objects)
            elif change == "HEAD":
                (stage / "HEAD").unlink()
                (stage / "HEAD").write_bytes(b"replacement")
            else:
                (stage / "hooks").mkdir()
                inserted = stage / "hooks/post-index-change"
                inserted.write_text("#!/bin/sh\ntouch hook-ran\n")
                inserted.chmod(0o700)
            _, err = process.communicate(b"change\0", timeout=10)
            assert process.returncode == 42, err
            assert contents(work) == before and not index.exists()
            if change == "lock":
                assert lock.read_bytes() == b"competing writer"
                lock.unlink()
            elif change == "HEAD":
                assert (stage / "HEAD").read_bytes() == b"replacement"
                shutil.rmtree(stage)
            else:
                # The executor must leave unfamiliar files alone, even on error.
                assert (stage / "objects").is_symlink() if change == "quarantine objects" else inserted.exists()
                shutil.rmtree(stage)
    print("PASS shim: concurrent lock, quarantine and hook changes fail closed")


if __name__ == "__main__":
    with tempfile.TemporaryDirectory() as tmp:
        exercise(Path(tmp).resolve(), sys.argv[1])
