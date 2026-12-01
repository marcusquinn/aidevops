# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
# Fail-closed expected-transition filter for gh-audit-anomaly-helper.sh.

def comparable_state:
  ((.before.capture_status // "ok") == "ok")
  and ((.after.capture_status // "ok") == "ok")
  and ((.delta.comparable // true) == true);

def framework_script($name):
  (.caller_script // "") as $script
  | ["/agents/scripts/", "/.agents/scripts/"]
  | any(.[]; . as $prefix | $script | endswith($prefix + $name));

def expected_approval_transition:
  comparable_state
  and (
    (.op == $issue_edit and .caller_function == "_approval_apply_issue_lifecycle_updates")
    or (.op == "pr_edit" and .caller_function == "_approval_apply_pr_lifecycle_updates")
  )
  and framework_script($approval_script)
  and .flags.approval_verified == "v2-current-state"
  and .suspicious == [("protected_label_removed:" + $nmr)]
  and (.delta.labels_removed // []) == [$nmr]
  and (((.delta.labels_added // []) - ["auto-dispatch", "status:available"]) | length == 0)
  and (.delta.title_delta_pct == 0)
  and (.delta.body_delta_pct == 0)
  and ((.before.labels // []) | index($nmr) != null)
  and ((.after.labels // []) | index($nmr) == null);

def expected_permission_approval_transition:
  comparable_state
  and .op == $issue_edit
  and .caller_function == "_apply_permission_approval_state"
  and framework_script("approval-helper-permissions.sh")
  and (.flags.permission_approval_verified == "v1-current-state"
       or .flags.permission_withdrawal_verified == "v1-current-state")
  and .suspicious == [("protected_label_removed:" + $permission)]
  and ((.delta.labels_removed // []) | index($permission) != null)
  and (((.delta.labels_removed // []) - [$permission, "status:blocked"]) | length == 0)
  and (((.delta.labels_added // []) - ["status:available", "auto-dispatch"]) | length == 0)
  and (.delta.title_delta_pct == 0)
  and (.delta.body_delta_pct == 0)
  and ((.before.labels // []) | index($permission) != null)
  and ((.after.labels // []) | index($permission) == null);

def expected_permission_block_transition:
  comparable_state
  and .op == $issue_edit
  and .caller_function == "permission_apply_block"
  and framework_script($permission_script)
  and ((.after.labels // []) | index($permission) != null)
  and (((.delta.labels_removed // []) | length) > 0)
  and (((.delta.labels_removed // []) - [
    "status:available", "status:queued", "status:claimed", "status:in-progress", "status:in-review"
  ]) | length == 0)
  and (((.delta.labels_added // []) - [$permission, "status:blocked"]) | length == 0)
  and (.delta.title_delta_pct == 0)
  and (.delta.body_delta_pct == 0)
  and ([.after.labels[]? | select(
    . == "status:queued"
    or . == "status:claimed"
    or . == "status:in-progress"
    or . == "status:in-review"
  )] | length == 0)
  and ([.before.labels[]? | select(
    . == "status:queued"
    or . == "status:claimed"
    or . == "status:in-progress"
    or . == "status:in-review"
  )] | length > 0)
  and ((.suspicious // []) | length > 0)
  and all(.suspicious[];
    . == "protected_label_removed:status:claimed"
    or . == "protected_label_removed:status:in-progress"
    or . == "protected_label_removed:status:in-review");

def expected_trusted_author_nmr_transition:
  comparable_state
  and .op == $issue_edit
  and .caller_function == "_nmr_edit_issue_labels"
  and framework_script($nmr_script)
  and .flags.trusted_author_nmr_verified == "v1-current-state"
  and .suspicious == [("protected_label_removed:" + $nmr)]
  and (.delta.labels_removed // []) == [$nmr]
  and ((.delta.labels_added // []) == []
    or (.delta.labels_added // []) == ["auto-dispatch"]
    or (.delta.labels_added // []) == ["hold-for-review"])
  and (.delta.title_delta_pct == 0)
  and (.delta.body_delta_pct == 0)
  and ((.before.labels // []) | index($nmr) != null)
  and ((.after.labels // []) | index($nmr) == null);

def expected_full_loop_review_transition:
  comparable_state
  and .op == $issue_edit
  and (
    (.flags.pr_review_handoff_verified == "v1-current-state" and (
    (.caller_function == "_label_issue_in_review"
      and framework_script($full_loop_commit_script))
    or (.caller_function == "main"
      and framework_script($full_loop_script))
    ))
    or (.caller_function == "_issue_review_handoff"
      and framework_script("gh-write-helper.sh")
      and .flags.pr_review_handoff_verified == "v2-owned-pr-current-state")
  )
  and .suspicious == ["protected_label_removed:status:in-progress"]
  and (.delta.labels_removed // []) == ["status:in-progress"]
  and (.delta.labels_added // []) == ["status:in-review"]
  and (.delta.title_delta_pct == 0)
  and (.delta.body_delta_pct == 0)
  and ((.before.labels // []) | index("status:in-progress") != null)
  and ((.before.labels // []) | index("status:in-review") == null)
  and ((.after.labels // []) | index("status:in-progress") == null)
  and ((.after.labels // []) | index("status:in-review") != null);

def core_status:
  test("^status:(available|queued|claimed|in-progress|in-review|done|blocked)$");

# New records only: never infer proof from a caller or backfill old log lines.
def expected_owned_lifecycle_transition:
  comparable_state
  and .op == $issue_edit
  and framework_script("gh-write-helper.sh")
  and (.caller_function == "_issue_status" or .caller_function == "_issue_edit_signed")
  and .flags.lifecycle_transition_verified == "v1-owned-current-state"
  and .delta.title_delta_pct == 0 and .delta.body_delta_pct == 0
  and ((.delta.labels_removed | length) == 1)
  and ((.delta.labels_added | length) == 1)
  and all(.delta.labels_removed[]; core_status)
  and all(.delta.labels_added[]; core_status)
  and ((.before.labels - .after.labels) == .delta.labels_removed)
  and ((.after.labels - .before.labels) == .delta.labels_added)
  and ([.before.labels[] | select(core_status)] | length) == 1
  and ([.after.labels[] | select(core_status)] | length) == 1
  and ((.suspicious | length) > 0)
  and all(.suspicious[];
    . == "protected_label_removed:status:claimed"
    or . == "protected_label_removed:status:in-progress"
    or . == "protected_label_removed:status:in-review");

# GH#38360: the runtime blocked exit also adds the one needs-* companion that
# names what unblocks it (headless-runtime-failure.sh
# _hrff_blocked_companion_label). Accept status:blocked plus at most one label
# from the canonical companion contract ($blocked_companions, built from
# _blocked_companion_contract); any other or additional added label stays
# reportable, and an unavailable contract ([]) restores the strict shape.
def blocked_exit_labels_added:
  (.delta.labels_added // []) as $added
  | (.after.labels // []) as $after_labels
  | ($added - ["status:blocked"]) as $companions
  | ($added | index("status:blocked") != null)
  and (($added | length) == (($companions | length) + 1))
  and (($companions | length) <= 1)
  and (($blocked_companions | type) == "array")
  # Scalar labels only: jq index() treats an array argument as a subsequence.
  and all($companions[]; type == "string" and (. as $label
    | ($blocked_companions | index($label)) != null
    and ($after_labels | index($label)) != null));

def expected_worker_blocked_exit_transition:
  comparable_state
  and .op == $issue_edit
  and .caller_function == "_hrff_project_blocked_exit"
  and framework_script("headless-runtime-failure.sh")
  and .flags.worker_blocked_exit_verified == "v1-release-persisted"
  and .suspicious == ["protected_label_removed:status:in-progress"]
  and (.delta.labels_removed // []) == ["status:in-progress"]
  and blocked_exit_labels_added
  and .delta.title_delta_pct == 0
  and .delta.body_delta_pct == 0
  and ((.before.labels // []) | index("status:in-progress") != null)
  and ((.after.labels // []) | index("status:blocked") != null);

def expected_feedback_redispatch_transition:
  comparable_state
  and .op == $issue_edit
  and .caller_function == "main"
  and framework_script("pulse-merge-feedback.sh")
  and .suspicious == ["protected_label_removed:status:in-review"]
  and (.delta.labels_removed // []) == ["status:in-review"]
  and (.delta.labels_added // []) == ["status:available"]
  and (.delta.title_delta_pct == 0)
  and (.delta.body_delta_pct == 0)
  and ((.before.labels // []) | index("origin:worker") != null)
  and ((.after.labels // []) | index("origin:worker") != null)
  and ([.before.labels[]?, .after.labels[]?]
    | any(startswith("source:ci-feedback") or startswith("source:review-feedback") or startswith("source:conflict-feedback")))
  and ((.before.labels // []) | index("status:in-review") != null)
  and ((.before.labels // []) | index("status:available") == null)
  and ((.after.labels // []) | index("status:in-review") == null)
  and ((.after.labels // []) | index("status:available") != null);

def expected_planning_publication_transition:
  comparable_state
  and .op == $issue_edit
  and .caller_function == "_publication_reconcile_one"
  and framework_script("planning-publication-reconcile.sh")
  and .flags.planning_publication_verified == "v1-current-state"
  and .suspicious == ["protected_label_removed:no-auto-dispatch"]
  and (.delta.labels_removed // []) == ["no-auto-dispatch"]
  and ((.delta.labels_added // []) | all(
    . == "auto-dispatch" or . == "status:available" or . == "status:blocked"
  ))
  and (.delta.title_delta_pct == 0)
  and (.delta.body_delta_pct == 0)
  and ((.before.labels // []) | index("no-auto-dispatch") != null)
  and ((.before.labels // []) | index("publication:pending") != null)
  and ((.after.labels // []) | index("no-auto-dispatch") == null)
  and ((.after.labels // []) | index("publication:pending") != null)
  and ((.after.labels // []) | index("auto-dispatch") != null);

# Snapshot-read failures are observability degradation, not evidence of a
# destructive mutation. Keep them in the immutable audit log, but do not file a
# security-anomaly issue unless the same entry contains another suspicious
# signal. Require the full non-comparable/null-delta shape so malformed or mixed
# records continue to fail closed into the report.
def unavailable_capture_only:
  ((.suspicious // []) | type) == "array"
  and ((.suspicious // []) | length) > 0
  and all(.suspicious[];
    . == "state_capture_unavailable:before"
    or . == "state_capture_unavailable:after")
  and ((.before.capture_status // "ok") == "unavailable"
    or (.after.capture_status // "ok") == "unavailable")
  and (.delta.comparable == false)
  and (.delta.title_delta_pct == null)
  and (.delta.body_delta_pct == null)
  and (.delta.labels_removed == null)
  and (.delta.labels_added == null);

select(try ((.suspicious | length) > 0) catch true)
| select((try (
  expected_approval_transition
  or expected_permission_approval_transition
  or expected_permission_block_transition
  or expected_trusted_author_nmr_transition
  or expected_full_loop_review_transition
  or expected_owned_lifecycle_transition
  or expected_worker_blocked_exit_transition
  or expected_feedback_redispatch_transition
  or expected_planning_publication_transition
  or unavailable_capture_only
) catch false) | not)
