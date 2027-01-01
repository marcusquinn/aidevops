"""Build deterministic validation zipapps without third-party Python packages."""

import argparse
import io
from pathlib import Path
import zipfile


SOURCES = ("__init__.py", "process.py", "runtime.py", "linux.py", "macos.py", "validation.py")
ENTRYPOINT = b"from worker_lifecycle.validation import main\nraise SystemExit(main())\n"
REGISTRY_SOURCES = ("__init__.py", "process.py", "runtime.py", "linux.py", "macos.py",
                    "storage.py", "events.py", "registry.py", "launch.py", "integration_validation.py",
                    "journal.py", "journal_archive.py", "journal_archive_lookup.py", "cli_errors.py",
                    "launch_state.py", "launch_lookup.py", "upgrade.py", "archive_path.py", "filesystem.py", "permissions.py",
                    "admission.py", "directory_handle.py", "cleanup_policy.py", "enrollment.py",
                    "cleanup_plan.py", "cleanup_repository.py", "preservation.py", "session.py", "creation.py",
                    # Optional shared-registry owner admission registry.py imports (GH#43068).
                    "owner_bridge.py",
                    # Git-ref WIP preservation retirement.py imports (GH#42502).
                    "wip_ref.py", "wip_capture.py",
                    # Shared trash executor retirement.py imports (GH#42504).
                    "trash.py", "trash_pressure.py", "retirement_trash.py",
                    "retirement.py", "retirement_containers.py",
                    # Shared Git runner, journal and lock primitives below retirement.py.
                    "git_command.py", "retirement_journal.py",
                    "retirement_locks.py", "retirement_lookup.py",
                    # Review-then-retire queue gate retirement.py imports (GH#42463).
                    "retirement_queue.py",
                    "retirement_proof.py", "retirement_proof_paths.py", "retirement_proof_batch.py",
                    "recovery.py", "absence.py", "restore_proof_evidence.py",
                    # Ephemeral sandbox location absence.py imports (GH#42538).
                    "ephemeral_sandbox.py",
                    # Terminal planned-retirement absence cleanup.py imports (GH#42299).
                    "retirement_absence.py",
                    "cleanup.py", "cleanup_cli.py", "bundle.py",
                    # Loaded only when a read-only or recovery handler runs.
                    "attribution.py", "path_release.py", "rebind.py",
                    "cleanup_failure.py", "cleanup_quarantine.py", "pull_requests.py",
                    # Per-reason hold scheduling cleanup.py imports (GH#42174).
                    "hold_policy.py",
                    # Advisory state files the quarantine and hold schedule share.
                    "pass_state.py",
                    "pull_requests_graphql.py", "refusal.py",
                    "interrupted_removal.py", "helper_budget.py",
                    "retirement_fence.py", "foreign_git.py", "foreign_proof.py",
                    "foreign_retirement.py", "never_owned.py",
                    # Reuse preflight exclusion (GH#41374).
                    "reuse_exclusion.py",
                    # Persistent Buzz agent worktree exclusion (GH#42082).
                    "persistent_agent.py",
                    # Registry-owned PR-finished retirement and backlog adoption (GH#41980).
                    "cleanup_scope.py", "finished_pull_requests.py",
                    # Unattended never-bound closure cleanup.py imports (GH#42309).
                    "never_bound.py",
                    # Extracted read-only Git/PR/fingerprint probes and unowned evidence (GH#42621).
                    "worktree_git.py", "unowned_evidence.py",
                    # Shared repos.json worktree_base_dir resolver (GH#43415).
                    "worktree_base.py")
REGISTRY_TESTS = ("test_storage.py", "test_events.py", "test_launch.py", "test_admission.py",
                  "test_admitted_launch.py", "test_directory_handle.py", "test_cleanup_policy.py",
                  "test_creation.py", "test_preservation.py", "test_retirement.py",
                  "test_retirement_resume.py", "test_retirement_cleanup.py",
                  "test_admission_recovery.py", "test_absence.py", "test_local_archive_verification.py")
ARCHIVE_SOURCES = (
    "native_git.py", "runtime-env.sh", "mkdir-exclusive.sh",
    "shared-constants.sh", "shared-constants-tooling.sh",
    "shared-constants-cleanup.sh", "shared-constants-ownership.sh",
    "portable-stat.sh", "managed-label-provisioning-lib.sh",
    "shared-gh-wrappers.sh", "shared-todo-commit.sh", "shared-temp-workspace.sh",
    "shared-approval-cli.sh", "shared-model-tier.sh", "shared-feature-toggles.sh",
    "shared-gh-wrappers-session.sh", "shared-gh-wrappers-create.sh",
    "gh-closing-reference-lib.sh", "shared-gh-wrappers-comment-selector.sh",
    "full-loop-helper-subject.sh",
    "shared-gh-wrappers-safe-edit.sh", "shared-gh-wrappers-status.sh",
    "shared-gh-wrappers-checks.sh", "privacy-guard-helper.sh",
    "worktree-archive-helper.sh", "worktree_recovery_timing.py",
    "worktree_archive_admin_entries.py",
    "worktree_archive_administration.py", "worktree_archive_auto_merge.py",
    "worktree_archive_base_source.py", "worktree_archive_codex_identity.py",
    "worktree_archive_deletions.py",
    "worktree_archive_dependencies.py", "worktree_archive_diagnostics.py",
    "worktree_archive_filesystem.py", "worktree_archive_fingerprint.py",
    "worktree_archive_git_metadata.py", "worktree_archive_git.py",
    "worktree_archive_history.py", "worktree_archive_index.py",
    "worktree_archive_local_verify.py",
    "worktree_archive_merge_capture.py", "worktree_archive_merge_index.py",
    "worktree_archive_merge_objects.py", "worktree_archive_merge_restore.py",
    "worktree_archive_objects.py", "worktree_archive_process.py",
    "worktree_archive_readiness.py", "worktree_archive_receipt.py",
    "worktree_archive_registration.py", "worktree_archive_restore.py",
    "worktree_archive_runtime_config.py", "worktree_archive_scratch.py",
    "worktree_archive_snapshot.py", "worktree_archive_sparse.py",
    "worktree_archive_state.py", "worktree_archive_submodule_paths.py",
    "worktree_archive_submodules.py",
    "worktree_archive_unsealed.py",
    "worktree_archive_untracked.py", "worktree_archive_xattrs.py",
)


def registry_members() -> set[str]:
    """Exact extraction allowlist, shared with the portable registry runner."""
    return {
        "__main__.py", "worker-launch.py", "worker-registry.py", "tests/__init__.py",
        *(f"worker_lifecycle/{name}" for name in REGISTRY_SOURCES),
        *(f"tests/{name}" for name in REGISTRY_TESTS),
        *(f"scripts/{name}" for name in ARCHIVE_SOURCES),
    }


def build(output: Path, suite: str = "process") -> None:
    """Write only a new artifact; callers choose another filename to rebuild."""
    root = Path(__file__).parent
    entries = {"__main__.py": ENTRYPOINT}
    if suite not in ("process", "registry"):
        raise ValueError("unsupported-validation-suite")
    sources = SOURCES if suite == "process" else REGISTRY_SOURCES
    entries.update({f"worker_lifecycle/{name}": (root / name).read_bytes() for name in sources})
    if suite == "registry":
        entries["__main__.py"] = b"from worker_lifecycle.integration_validation import main\nraise SystemExit(main())\n"
        entries["worker-launch.py"] = (root.parent / "worker-launch.py").read_bytes()
        entries["worker-registry.py"] = (root.parent / "worker-registry.py").read_bytes()
        entries["tests/__init__.py"] = b""
        entries.update({f"tests/{name}": (root.parent / "tests" / name).read_bytes() for name in REGISTRY_TESTS})
        scripts = root.parent.parent / "scripts"
        entries.update({f"scripts/{name}": (scripts / name).read_bytes()
                        for name in ARCHIVE_SOURCES})
        if set(entries) != registry_members():
            raise ValueError("registry-bundle-members-mismatch")
    buffer = io.BytesIO()
    with zipfile.ZipFile(buffer, "w", compression=zipfile.ZIP_DEFLATED) as archive:
        for name, content in sorted(entries.items()):
            info = zipfile.ZipInfo(name, date_time=(1980, 1, 1, 0, 0, 0))
            info.create_system = 3
            info.external_attr = 0o100644 << 16
            info.compress_type = zipfile.ZIP_DEFLATED
            archive.writestr(info, content)
    with output.open("xb") as stream:
        stream.write(buffer.getvalue())


def main() -> int:
    """Build the single-file lifecycle bundle from the command line."""
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--output", type=Path, required=True, help="new .pyz filename; existing files are never overwritten")
    parser.add_argument("--suite", choices=("process", "registry"), default="process")
    args = parser.parse_args()
    try:
        build(args.output, args.suite)
    except OSError:
        parser.exit(2, "Cannot create bundle: verify source files and choose a new output in an existing directory.\n")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
