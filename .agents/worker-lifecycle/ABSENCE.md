# Reconciling absent worktrees

An admission reserves a path; it is not proof that a worktree still exists.
An interrupted enrollment can leave an admission without an admitted owner or a
creation receipt. A worktree removed outside the retirement executor can leave
an admission with creation history but no retirement completion. Neither case
proves that results were preserved. Missing directories must not be reported as
failed archives or repeatedly occupy the cleanup queue forever.

## Terminal reconciliation

The scheduled admission cleanup handles missing sources separately from physical
retirement. `absence.reconcile_absence`:

1. Acquires the existing generation retirement lock and checks for a prior outcome.
2. Defers to a recorded retirement plan instead of abandoning a private relocation.
3. Pins the accessible canonical parent and checks the source with `lstat`.
   A missing parent, permission error, dangling link or replacement is not accepted
   as confirmed source absence, with two exceptions for a missing parent: an
   unbound reservation without a creation receipt, and a retired parent (below).
4. Refreshes registered owners. Live, unknown or observation-only owners prevent
   finalization. An empty reservation is eligible only without a creation receipt.
5. In one admission writer transaction, rechecks the exact owner IDs, versions and
   ended states, checks the creation receipt and checks absence/parent identity again.
6. Appends `worktree-absence-reconciled` and deletes only that generation's admission.

The journal outcome is `source-disappeared` when a valid creation receipt exists,
otherwise `creation-unconfirmed`. The latter does **not** claim that no directory
ever existed. Both record `preservation=unverified` and `cleanup_authorized=false`.
No files, archives, Git administration, generations, bindings or run history are
deleted. No schema migration or new database is required.

### Retired parent (GH#42174)

Restore-proof slots under `<archive-root>/.producer-transactions/` and test
fixtures nested inside removed worktrees lose their whole parent tree, so they
were held as `source-absence-unconfirmed/parent-missing` forever. The cleanup
pass reconciles such an admission with outcome `parent-retired` (and
`reason=parent-missing`) only when all of these hold:

- the path and its parent are absent below a recognized boundary (below);
- the path is not a registered canonical repository and not a direct child of
  the worktree base;
- every registered run is admitted and ended after a refresh, and a creation
  receipt names one of them (steps 4-5 above).

The rule releases the reservation only, inside the same writer transaction, and
records `preservation=unverified`. Older readers see one more `outcome` value of
an existing event type. Explicit `release-vacant-path` keeps the original rules.

Ordinary boundaries are the nearest existing ancestor equal to the real
`<archive-root>/.producer-transactions` directory or worktree base
(`AIDEVOPS_WORKTREE_BASE_DIR`, `repos.json` `worktree_base_dir`, or the default), and ephemeral `aidevops-sbx-*`
sandboxes under the user runtime directory.

For **unplanned absence only**, the whole first subtree must have vanished
below one of these additional private boundaries (GH#42823):

- the native macOS user temp directory, not `$TMPDIR` or shared `/tmp`;
- the default `~/.aidevops/.agent-workspace/tmp`, not a workspace override;
- the default sensitive temp root `~/.aidevops-private/tmp` (headless auth
  isolation directories), not an `AIDEVOPS_SENSITIVE_TEMP_DIR` override;
- an archive producer transaction with a private regular `journal.json`,
  only for its exact `.restore-XXXXXXXX/worktree` layout.

The boundary must be a canonical, user-owned mode-0700 directory. Cleanup
pins it across owner refresh and rechecks its identity, permissions and the
missing subtree at commit. An existing job directory or dangling link blocks
this rule. The location does **not** identify a remover: the absence remains
visible in attribution and does not count as retirement.

New admissions serialize against the writer transaction. A racing owner or changed
directory produces a retry, not a terminal outcome. Journal and admission release
commit together; failures roll back both. A replay returns its historical outcome
without inspecting or modifying a replacement generation at the same pathname.

## Fixed-path reuse (GH#37706)

Fixed-path producers (Buzz host agents) re-create a tree at the same path. A generation
whose tree vanished before retirement finished keeps its path reservation, so enrolling
the replacement refuses with `reserved-path-without-enrollment-marker` (or
`create-worktree` with `generation-path-reserved`). Neither command below deletes files,
archives or Git data.

- `release-vacant-path --path P`: while P is absent, runs the reconciliation above for
  its reserving generation. `worktree_create_registered` calls it before every creation;
  `no-reservation` and `path-present` are no-ops.
- `release-replaced-path --path P [--confirm]`: operator recovery once a replacement
  already occupies P. Eligible only when P's linked tree has no generation marker, the
  reserving generation has no planned retirement, and every bound run was admitted and
  has ended. It previews by default; `--confirm` journals `replaced-path-released`
  evidence and releases the reservation in one writer transaction. The operator confirms
  the tree at P is not the reserving generation with its marker removed (that case is
  `generation-marker-missing`). Then enroll the replacement normally.

## Reporting

`cleanup` returns `reconciled` separately from `retired`, `held` and `failed`.
Reconciled generations disappear from the admission queue on the next pass. They
do not increment removed/archive counts. An inaccessible parent remains observable
as `source-absence-unconfirmed`; no admission is released in that case.

`archive_failed` counts confirmed failures of the archive helper's capture,
verification and source-comparison commands, not every cleanup exception. Other
errors remain in `failed` and per-candidate diagnostics. Legacy archive-helper
failures contribute to the combined archive-failure count too.

Diagnostics retain the candidate path/generation, safe validation code, errno or
command operation/exit status. Raw command arguments and stdout/stderr are never
copied into reports. Only bounded `merge:`/`git_admin:` validation codes are extracted
from archive-helper errors; paths and error descriptions are omitted. This does
not add support for any archive format or bypass a preservation refusal.

## Verification

`tests.test_absence` exercises actual disposable Git repositories and registry
transactions, including empty reservations, ended/live/unknown owners, competing
admission, replacements, missing parents, access errors, rollback and path reuse.
Existing retirement/recovery tests cover private relocation resumption. The new
tests and implementation are included in the portable registry validation bundle.
