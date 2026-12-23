#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)" || exit 1
REPO_ROOT="$(cd "${SCRIPT_DIR}/../../.." && pwd)" || exit 1
WORKFLOW="${REPO_ROOT}/.github/workflows/issue-sync-reusable.yml"
MAINTENANCE_WORKFLOW="${REPO_ROOT}/.github/workflows/issue-sync-artifact-maintenance-reusable.yml"
SELF_CALLER="${REPO_ROOT}/.github/workflows/issue-sync.yml"
CALLER_TEMPLATE="${REPO_ROOT}/.agents/templates/workflows/issue-sync-caller.yml"
HELPER="${SCRIPT_DIR}/../forge-event-helper.sh"
STATE_HELPER="${SCRIPT_DIR}/../forge-coordinator-state-helper.sh"
PROJECTION_REDUCER="${SCRIPT_DIR}/../task-projection-reducer.mjs"

python3 - "$WORKFLOW" "$MAINTENANCE_WORKFLOW" "$SELF_CALLER" "$CALLER_TEMPLATE" <<'PY'
import sys, yaml
with open(sys.argv[1], encoding="utf-8") as stream:
    workflow = yaml.safe_load(stream)
with open(sys.argv[2], encoding="utf-8") as stream:
    maintenance = yaml.safe_load(stream)
with open(sys.argv[3], encoding="utf-8") as stream:
    self_caller = yaml.safe_load(stream)
with open(sys.argv[4], encoding="utf-8") as stream:
    caller_template = yaml.safe_load(stream)
jobs = workflow["jobs"]
assert "forge-event" in jobs
assert {"sync-on-push", "sync-on-issue", "manual-sync", "sync-on-pr-merge", "label-pr", "check-issue-link", "guard-persistent-issues", "label-closure-reason"} <= set(jobs)
normal = yaml.safe_dump(jobs["forge-event"])
assert "forge-event-helper.sh" in normal
assert "forge-event-mapping-helper.sh" in normal
assert "task-publication-worker-helper.sh" in normal
assert "forge-coordinator-state-helper.sh" in normal
assert "upload-artifact" in normal
projection_checkout = next(step for step in jobs["forge-event"]["steps"] if step.get("name") == "Checkout repository projection")
assert projection_checkout["with"]["ref"] == "${{ github.event_name == 'push' && github.sha || github.event.repository.default_branch }}"
assert projection_checkout["with"]["token"] == "${{ secrets.GITHUB_TOKEN }}"
restore = next(step for step in jobs["forge-event"]["steps"] if step.get("name") == "Restore durable coordinator state")
assert restore["id"] == "coordinator-restore"
assert ".restore-deferred" in restore["run"]
ingest = next(step for step in jobs["forge-event"]["steps"] if step.get("name") == "Ingest event and execute publication queue")
assert ingest["env"]["GH_TOKEN"] == "${{ secrets.GITHUB_TOKEN }}"
assert "steps.coordinator-restore.outputs.available == 'true'" in ingest["if"]
upload = next(step for step in jobs["forge-event"]["steps"] if step.get("name") == "Upload durable coordinator state")
assert upload["id"] == "coordinator-upload"
assert upload["with"]["name"] == "forge-coordinator-${{ github.repository_id }}"
assert upload["with"]["retention-days"] == 30
keepalive = next(step for step in jobs["forge-event"]["steps"] if step.get("name") == "Evaluate coordinator checkpoint keepalive")
assert keepalive["id"] == "coordinator-keepalive"
assert "github.event_name == 'schedule'" in keepalive["if"]
assert "keepalive-due" in keepalive["run"]
assert "github.event_name != 'schedule'" in ingest["if"]
assert jobs["forge-event"]["permissions"]["actions"] == "read"
assert jobs["forge-event"]["outputs"]["coordinator_artifact_id"] == "${{ steps.coordinator-upload.outputs.artifact-id }}"
assert workflow[True]["workflow_call"]["outputs"]["coordinator_artifact_id"]["value"] == "${{ jobs.forge-event.outputs.coordinator_artifact_id }}"
assert not any(step.get("name") == "Prune superseded coordinator checkpoints" for step in jobs["forge-event"]["steps"])
maintenance_jobs = maintenance["jobs"]
assert maintenance_jobs["plan"]["permissions"]["actions"] == "read"
assert maintenance_jobs["apply"]["permissions"]["actions"] == "write"
assert "cleanup-plan" in maintenance_jobs["plan"]["steps"][-1]["run"]
assert "cleanup-apply" in maintenance_jobs["apply"]["steps"][-1]["run"]
for caller in (self_caller, caller_template):
    caller_jobs = caller["jobs"]
    assert caller_jobs["sync"]["permissions"]["actions"] == "read"
    cleanup = caller_jobs["coordinator-artifact-maintenance"]
    assert cleanup["permissions"]["actions"] == "write"
    assert cleanup["needs"] == "sync"
    assert cleanup["with"]["protected_artifact_id"] == "${{ needs.sync.outputs.coordinator_artifact_id }}"
    assert "AIDEVOPS_COORDINATOR_ARTIFACT_CLEANUP" in cleanup["with"]["mode"]
    assert cleanup["with"]["mode"].endswith("'plan' && 'plan' || 'apply' }}")
    assert caller[True]["schedule"][0]["cron"]
persist = next(step for step in jobs["forge-event"]["steps"] if step.get("name") == "Persist durable coordinator state")
assert persist["id"] == "coordinator-persist"
assert "coordinator-keepalive.outputs.due == 'true'" in persist["if"]
assert "steps.coordinator-persist.outcome == 'success'" in upload["if"]
push_checkout = next(step for step in jobs["sync-on-push"]["steps"] if step.get("name") == "Checkout")
assert push_checkout["with"]["token"] == "${{ steps.sync-pat.outputs.sync_pat_valid == 'true' && secrets.SYNC_PAT || secrets.GITHUB_TOKEN }}"
push_warning = next(step for step in jobs["sync-on-push"]["steps"] if step.get("name") == "Check SYNC_PAT visibility (t2166)")
assert push_warning["id"] == "sync-pat"
assert push_warning["env"]["SYNC_PAT"] == "${{ secrets.SYNC_PAT }}"
assert "sync_pat_valid=false" in push_warning["run"]
assert "sync_pat_valid=true" in push_warning["run"]
assert "SYNC_PAT not present" in push_warning["run"]
# GH#41865: every checkout in issue-sync reusable workflows uses blobless
# partial fetch + sparse-checkout, and skipped push/issue jobs do not run
# unconditional framework checkouts.
push_framework_checkout = next(step for step in jobs["sync-on-push"]["steps"] if step.get("name") == "Checkout aidevops framework scripts")
assert push_framework_checkout.get("if") == "steps.check-author.outputs.skip != 'true'"
issue_framework_checkout = next(step for step in jobs["sync-on-issue"]["steps"] if step.get("name") == "Checkout aidevops framework scripts")
assert issue_framework_checkout.get("if") == "steps.check-issue.outputs.sync == 'true'"
for wf_name, wf_jobs in (("issue-sync-reusable.yml", jobs), ("issue-sync-artifact-maintenance-reusable.yml", maintenance_jobs)):
    for job_id, job in wf_jobs.items():
        for step in job.get("steps", []):
            uses = step.get("uses", "")
            if uses.startswith("actions/checkout@"):
                with_cfg = step.get("with", {})
                assert with_cfg.get("filter") == "blob:none", f"{wf_name}:{job_id}:{step.get('name')} missing filter: blob:none"
                sparse = str(with_cfg.get("sparse-checkout", "")).strip()
                assert sparse, f"{wf_name}:{job_id}:{step.get('name')} missing sparse-checkout"
                if with_cfg.get("path") == "__aidevops" or wf_name == "issue-sync-artifact-maintenance-reusable.yml":
                    assert ".agents/scripts" in sparse, f"{wf_name}:{job_id}:{step.get('name')} missing .agents/scripts in sparse-checkout"
                else:
                    assert with_cfg.get("sparse-checkout-cone-mode") is False, f"{wf_name}:{job_id}:{step.get('name')} caller checkout must use non-cone sparse-checkout"
                    assert "/TODO.md" in sparse and "/todo/done/" in sparse and "/todo/tasks/" in sparse, f"{wf_name}:{job_id}:{step.get('name')} caller sparse-checkout missing planning paths"
PY

for caller in "$SELF_CALLER" "$CALLER_TEMPLATE"; do
	grep -q 'types: \[opened, edited, assigned, closed, reopened\]' "$caller"
	grep -q 'types: \[closed\]' "$caller"
	if grep -q 'types: \[opened, edited, closed, reopened\]' "$caller"; then
		printf 'FAIL unsupported pull-request actions remain canonical in %s\n' "$caller" >&2
		exit 1
	fi
	grep -q 'subject_id:' "$caller"
	grep -q 'cursor:' "$caller"
	grep -q 'task_id:' "$caller"
done

# Projection reduction is byte-targeted, idempotent, and atomic when any
# transition in a coalesced batch cannot resolve exactly one task row.
projection_root=$(mktemp -d)
printf '# Tasks\n- [ ] t42 mapped task\n- [ ] t42.1 child task\n' >"${projection_root}/TODO.md"
projection_result=$(node "$PROJECTION_REDUCER" --repository-path "$projection_root" <<<'[{"kind":"task.completed","taskId":"t42"}]')
[[ "$(jq -r '.changed' <<<"$projection_result")" == "true" ]]
[[ "$(<"${projection_root}/TODO.md")" == $'# Tasks\n- [x] t42 mapped task\n- [ ] t42.1 child task' ]]
projection_before=$(cksum "${projection_root}/TODO.md")
projection_result=$(node "$PROJECTION_REDUCER" --repository-path "$projection_root" <<<'[{"kind":"task.completed","taskId":"t42"}]')
[[ "$(jq -r '.changed' <<<"$projection_result")" == "false" ]]
if node "$PROJECTION_REDUCER" --repository-path "$projection_root" \
	<<<'[{"kind":"task.available","taskId":"t42"},{"kind":"task.completed","taskId":"t99"}]' >/dev/null 2>&1; then
	printf 'FAIL unresolved coalesced transition changed a partial projection\n' >&2
	exit 1
fi
[[ "$(cksum "${projection_root}/TODO.md")" == "$projection_before" ]]
rm -rf "$projection_root"

test_root=$(mktemp -d)
trap 'rm -rf "$test_root"' EXIT
mkdir -p "${test_root}/scripts"
cp "$HELPER" "${test_root}/scripts/forge-event-helper.sh"
cat >"${test_root}/scripts/task-coordinator.mjs" <<'STUB'
#!/usr/bin/env node
import { writeFileSync } from "node:fs";
writeFileSync(process.env.FORGE_EVENT_ARGS_FILE, `${process.argv.slice(2).join(" ")}\n`);
STUB
chmod +x "${test_root}/scripts/task-coordinator.mjs"

args_file="${test_root}/args"
FORGE_EVENT_ARGS_FILE="$args_file" EVENT_NAME=issues EVENT_ACTION=assigned EVENT_SUBJECT_ID=I_42 \
	EVENT_CURSOR=2026-07-12T12:00:00Z EVENT_OPERATION_ID=delivery-42 EVENT_DELIVERY_ID=delivery-42 \
	EVENT_CURSOR_TIEBREAKER=run-42 REPOSITORY_ID=R_1 REPOSITORY_PATH="$test_root" \
	REPOSITORY_SLUG=owner/repo bash "${test_root}/scripts/forge-event-helper.sh"
grep -q -- '--repository-id R_1' "$args_file"
grep -q -- '--event-kind issue --action assigned --subject-id I_42' "$args_file"
grep -q -- '--delivery-id delivery-42 --cursor-tiebreaker run-42' "$args_file"

FORGE_EVENT_ARGS_FILE="$args_file" EVENT_NAME=pull_request_target EVENT_ACTION=closed EVENT_MERGED=true \
	EVENT_SUBJECT_ID=PR_7 EVENT_CURSOR=2026-07-12T13:00:00Z EVENT_OPERATION_ID=delivery-7 \
	EVENT_DELIVERY_ID=delivery-7 EVENT_CURSOR_TIEBREAKER=run-7 \
	REPOSITORY_ID=R_1 REPOSITORY_SLUG=owner/repo bash "${test_root}/scripts/forge-event-helper.sh"
grep -q -- '--event-kind pull_request --action merged --subject-id PR_7' "$args_file"

# Artifact restore selects the newest repository-scoped state and logs exact API calls.
mkdir -p "${test_root}/bin" "${test_root}/state"
cat >"${test_root}/bin/gh" <<'GH'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"$GH_CALL_LOG"
if [[ "$*" == *"actions/artifacts?name=forge-coordinator-R_1&per_page=1"* ]]; then
	[[ "$*" != *"--jq"* ]] || exit 64
	if [[ "${GH_EMPTY_EXACT:-0}" == "1" ]]; then
		printf '{"artifacts":[]}\n'
		exit 0
	fi
	printf '{"artifacts":[{"id":24,"name":"forge-coordinator-R_1","created_at":"2026-02-01T00:00:00Z","expired":false}]}\n'
	exit 0
fi
if [[ "$*" == *"actions/artifacts?per_page=100"* ]]; then
	if [[ "${GH_INCOMPLETE_LEGACY:-0}" == "1" ]]; then
		printf '{"total_count":101,"artifacts":[{"id":22,"name":"unrelated","created_at":"2026-03-01T00:00:00Z","expired":false}]}\n'
		exit 0
	fi
	printf '{"total_count":3,"artifacts":[{"id":22,"name":"forge-coordinator-R_1-old","created_at":"2026-01-01T00:00:00Z","expired":false},{"id":23,"name":"forge-coordinator-R_1-new","created_at":"2026-02-01T00:00:00Z","expired":false},{"id":25,"name":"forge-coordinator-R_1-expired","created_at":"2026-03-01T00:00:00Z","expired":true}]}\n'
	exit 0
fi
if [[ "${GH_DOWNLOAD_RATE_LIMIT:-0}" == "1" && "$*" == *"/zip"* ]]; then
	printf 'gh: You have exceeded a secondary rate limit. (HTTP 403)\n' >&2
	exit 1
fi
[[ "$*" != *$'\n'* ]] || exit 1
printf 'fixture archive'
GH
cat >"${test_root}/bin/unzip" <<'UNZIP'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"$GH_CALL_LOG"
printf 'durable-db\n' >"${@: -1}/tasks.db"
UNZIP
chmod +x "${test_root}/bin/gh" "${test_root}/bin/unzip"
jq_dir=$(dirname "$(command -v jq)")
GH_CALL_LOG="${test_root}/api.log" PATH="${test_root}/bin:${jq_dir}:/usr/bin:/bin" bash "$STATE_HELPER" restore "${test_root}/state" owner/repo R_1
[[ "$(cat "${test_root}/state/tasks.db")" == "durable-db" ]]
grep -q 'repos/owner/repo/actions/artifacts?name=forge-coordinator-R_1&per_page=1' "${test_root}/api.log"
if grep -q -- '--paginate\|--slurp' "${test_root}/api.log"; then
	printf 'FAIL: coordinator restore must not paginate all repository artifacts\n' >&2
	exit 1
fi
if grep -q -- '--jq' "${test_root}/api.log"; then
	printf 'FAIL: gh api must not combine --slurp with --jq\n' >&2
	exit 1
fi
grep -q 'repos/owner/repo/actions/artifacts/24/zip' "${test_root}/api.log"
[[ "$(grep -c '/zip' "${test_root}/api.log")" -eq 1 ]]

# Repositories without a stable-name checkpoint use exactly one legacy page.
mkdir -p "${test_root}/legacy-state"
: >"${test_root}/legacy-api.log"
GH_EMPTY_EXACT=1 GH_CALL_LOG="${test_root}/legacy-api.log" PATH="${test_root}/bin:${jq_dir}:/usr/bin:/bin" \
	bash "$STATE_HELPER" restore "${test_root}/legacy-state" owner/repo R_1
[[ "$(<"${test_root}/legacy-state/tasks.db")" == "durable-db" ]]
grep -q 'repos/owner/repo/actions/artifacts?per_page=100' "${test_root}/legacy-api.log"
grep -q 'repos/owner/repo/actions/artifacts/23/zip' "${test_root}/legacy-api.log"
if grep -q -- '--paginate\|--slurp' "${test_root}/legacy-api.log"; then
	printf 'FAIL: legacy coordinator restore must remain one-page bounded\n' >&2
	exit 1
fi

# An incomplete bounded legacy page explicitly bootstraps the stable-name path.
mkdir -p "${test_root}/incomplete-state"
GH_EMPTY_EXACT=1 GH_INCOMPLETE_LEGACY=1 GH_CALL_LOG="${test_root}/incomplete-api.log" PATH="${test_root}/bin:${jq_dir}:/usr/bin:/bin" \
	bash "$STATE_HELPER" restore "${test_root}/incomplete-state" owner/repo R_1 2>"${test_root}/incomplete-error"
[[ -f "${test_root}/incomplete-state/.restore-empty-init" ]]
[[ ! -f "${test_root}/incomplete-state/.restore-deferred" ]]
[[ ! -f "${test_root}/incomplete-state/tasks.db" ]]
grep -q 'initializing one stable-name checkpoint' "${test_root}/incomplete-error"

# Installation rate exhaustion defers publication without replacing the checkpoint.
mkdir -p "${test_root}/rate-limit-bin" "${test_root}/rate-limited-state"
cat >"${test_root}/rate-limit-bin/gh" <<'GH'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"$GH_CALL_LOG"
printf 'gh: API rate limit exceeded for installation. (HTTP 403)\n' >&2
exit 1
GH
chmod +x "${test_root}/rate-limit-bin/gh"
printf 'durable-db\n' >"${test_root}/rate-limited-state/tasks.db"
: >"${test_root}/rate-limit.log"
GH_CALL_LOG="${test_root}/rate-limit.log" PATH="${test_root}/rate-limit-bin:${jq_dir}:/usr/bin:/bin" \
	bash "$STATE_HELPER" restore "${test_root}/rate-limited-state" owner/repo R_1 2>"${test_root}/rate-limit-error"
[[ "$(<"${test_root}/rate-limited-state/tasks.db")" == "durable-db" ]]
[[ -f "${test_root}/rate-limited-state/.restore-deferred" ]]
grep -q 'Coordinator restore deferred' "${test_root}/rate-limit-error"
[[ "$(grep -c 'actions/artifacts' "${test_root}/rate-limit.log")" -eq 1 ]]
if grep -q '/zip' "${test_root}/rate-limit.log"; then
	printf 'FAIL rate-limited artifact listing attempted a download\n' >&2
	exit 1
fi

# Secondary limits from the artifact download endpoint also preserve state.
mkdir -p "${test_root}/download-limited-state"
printf 'durable-db\n' >"${test_root}/download-limited-state/tasks.db"
GH_DOWNLOAD_RATE_LIMIT=1 GH_CALL_LOG="${test_root}/download-rate-limit.log" PATH="${test_root}/bin:${jq_dir}:/usr/bin:/bin" \
	bash "$STATE_HELPER" restore "${test_root}/download-limited-state" owner/repo R_1 2>"${test_root}/download-rate-limit-error"
[[ -f "${test_root}/download-limited-state/.restore-deferred" ]]
[[ "$(<"${test_root}/download-limited-state/tasks.db")" == "durable-db" ]]
grep -q 'secondary rate limit' "${test_root}/download-rate-limit-error"

# A malformed multi-line selector result must fail before URL construction.
mkdir -p "${test_root}/malformed-bin"
cat >"${test_root}/malformed-bin/jq" <<'JQ'
#!/usr/bin/env bash
printf '22\n23\n'
JQ
chmod +x "${test_root}/malformed-bin/jq"
: >"${test_root}/api.log"
if GH_CALL_LOG="${test_root}/api.log" PATH="${test_root}/malformed-bin:${test_root}/bin:/usr/bin:/bin" \
	bash "$STATE_HELPER" restore "${test_root}/state" owner/repo R_1 2>"${test_root}/restore-error"; then
	printf 'FAIL malformed artifact ID unexpectedly restored\n' >&2
	exit 1
fi
grep -q 'Invalid coordinator artifact ID' "${test_root}/restore-error"
if grep -q '/zip' "${test_root}/api.log"; then
	printf 'FAIL malformed artifact ID reached the download endpoint\n' >&2
	exit 1
fi

# Exercise restore failures without touching durable state.
mkdir -p "${test_root}/invalid-bin"
cat >"${test_root}/invalid-bin/gh" <<'GH'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"$GH_CALL_LOG"
phase="exact"
[[ "$*" == *"per_page=100"* ]] && phase="legacy"
[[ "$*" == *"/zip"* ]] && phase="zip"
if [[ "${GH_INVALID_PHASE:-}" == "$phase" ]]; then
	case "${GH_INVALID_MODE:-}" in
	cli-json) printf 'gh: unexpected end of JSON input SECRET-BODY\n' >&2; exit 1 ;;
	cli-auth) printf 'gh: Bad credentials (HTTP 401)\n' >&2; exit 1 ;;
	cli-missing) printf 'gh: Not Found (HTTP 404)\n' >&2; exit 1 ;;
	empty) exit 0 ;;
	notjson) printf '<html>oops</html>\n'; exit 0 ;;
	wrongshape) printf '{"artifacts":"nope"}\n'; exit 0 ;;
	esac
fi
case "$phase" in
exact)
	if [[ "${GH_INVALID_PHASE:-}" == "zip" ]]; then
		printf '{"artifacts":[{"id":42,"name":"forge-coordinator-R_1","expired":false}]}\n'
	else
		printf '{"artifacts":[]}\n'
	fi
	;;
legacy) printf '{"total_count":1,"artifacts":[{"id":23,"name":"forge-coordinator-R_1-new","created_at":"2026-02-01T00:00:00Z","expired":false}]}\n' ;;
zip) printf 'partial' ;;
esac
GH
chmod +x "${test_root}/invalid-bin/gh"
run_invalid_case() {
	local name="$1" phase="$2" mode="$3"
	local dir="${test_root}/invalid-${name}"
	mkdir -p "$dir"
	printf 'durable-db\n' >"${dir}/tasks.db"
	: >"${dir}.log"
	local rc=0
	GH_INVALID_PHASE="$phase" GH_INVALID_MODE="$mode" GH_CALL_LOG="${dir}.log" \
		PATH="${test_root}/invalid-bin:${test_root}/bin-unzip-fail:${jq_dir}:/usr/bin:/bin" \
		bash "$STATE_HELPER" restore "$dir" owner/repo R_1 2>"${dir}.err" || rc=$?
	INVALID_RC=$rc
	INVALID_DIR=$dir
	[[ "$(<"${dir}/tasks.db")" == "durable-db" ]]
	[[ ! -f "${dir}/.restore-empty-init" ]]
	[[ ! -f "${dir}/state.zip" ]]
	if grep -q 'SECRET-BODY' "${dir}.err"; then
		printf 'FAIL diagnostics leaked response body (%s)\n' "$name" >&2
		exit 1
	fi
	return 0
}
mkdir -p "${test_root}/bin-unzip-fail"
printf '#!/usr/bin/env bash\nexit 9\n' >"${test_root}/bin-unzip-fail/unzip"
chmod +x "${test_root}/bin-unzip-fail/unzip"
for case_spec in "exact-cli:exact:cli-json:exact-name-inventory" "legacy-cli:legacy:cli-json:legacy-inventory" "zip-cli:zip:cli-json:zip-download" \
	"exact-empty:exact:empty:exact-name-inventory" "exact-notjson:exact:notjson:exact-name-inventory" "exact-shape:exact:wrongshape:exact-name-inventory" \
	"legacy-empty:legacy:empty:legacy-inventory" "legacy-shape:legacy:wrongshape:legacy-inventory"; do
	IFS=: read -r c_name c_phase c_mode c_label <<<"$case_spec"
	run_invalid_case "$c_name" "$c_phase" "$c_mode"
	[[ "$INVALID_RC" -eq 0 ]]
	[[ -f "${INVALID_DIR}/.restore-deferred" ]]
	grep -q "phase=${c_label}" "${INVALID_DIR}.err"
	grep -q 'Coordinator restore deferred' "${INVALID_DIR}.err"
	case "$c_phase" in
	exact) [[ "$(grep -c 'actions/artifacts' "${INVALID_DIR}.log")" -eq 1 ]] ;;
	legacy) [[ "$(grep -c 'actions/artifacts' "${INVALID_DIR}.log")" -eq 2 ]] ;;
	esac
	if [[ "$c_phase" != "zip" ]] && grep -q '/zip' "${INVALID_DIR}.log"; then
		printf 'FAIL invalid inventory reached the download endpoint (%s)\n' "$c_name" >&2
		exit 1
	fi
done

# Issue Sync runs 51387654641 and 51391820148: exact inventory succeeded,
# then the listed artifact disappeared before its zip could be downloaded.
run_invalid_case vanished zip cli-missing
[[ "$INVALID_RC" -eq 0 ]]
[[ -f "${INVALID_DIR}/.restore-deferred" ]]
grep -q 'actions/artifacts/42/zip' "${INVALID_DIR}.log"
grep -q 'phase=zip-download category=artifact_vanished' "${INVALID_DIR}.err"
grep -q 'Coordinator restore deferred' "${INVALID_DIR}.err"

# Neither a 404 during inventory nor a 401 during download is that race.
run_invalid_case missing-inventory exact cli-missing
[[ "$INVALID_RC" -ne 0 ]]
[[ ! -f "${INVALID_DIR}/.restore-deferred" ]]
grep -q 'phase=exact-name-inventory category=gh_failure' "${INVALID_DIR}.err"
run_invalid_case zip-auth zip cli-auth
[[ "$INVALID_RC" -ne 0 ]]
[[ ! -f "${INVALID_DIR}/.restore-deferred" ]]
grep -q 'phase=zip-download category=gh_failure' "${INVALID_DIR}.err"

# Authorization failures and extraction failures remain explicit failures.
run_invalid_case auth exact cli-auth
[[ "$INVALID_RC" -ne 0 ]]
[[ ! -f "${INVALID_DIR}/.restore-deferred" ]]
grep -q 'phase=exact-name-inventory category=gh_failure' "${INVALID_DIR}.err"
run_invalid_case unzip legacy ""
[[ "$INVALID_RC" -ne 0 ]]
[[ ! -f "${INVALID_DIR}/.restore-deferred" ]]
grep -q 'phase=extraction' "${INVALID_DIR}.err"

# HTTP metadata uses the original read; bodies, other headers and malformed fields
# must never reach either output stream. These fixtures perform no network calls.
mkdir -p "${test_root}/http-bin"
cat >"${test_root}/http-bin/gh" <<'GH'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"$GH_CALL_LOG"
if [[ "$*" == "--version" ]]; then
	[[ "$GH_HTTP_MODE" != "unknown" ]] || { printf 'SECRET-VERSION\n'; exit 0; }
	printf 'gh version 2.92.0 (2026-04-29)\nSECRET-VERSION-EXTRA\n'
	exit 0
fi
if [[ "$*" == *"/zip" ]]; then
	[[ "$*" != *"--include"* ]] || exit 64
	printf 'fixture archive'
	exit 0
fi
[[ "$*" == "api --include repos/owner/repo/actions/artifacts?"* ]] || exit 65
if [[ "$GH_HTTP_MODE" == "legacy-error" && "$*" == *"?name="* ]]; then
	printf 'HTTP/2.0 200 OK\r\nContent-Type: application/json\r\n\r\n{"artifacts":[]}\n'
	exit 0
fi
if [[ "$GH_HTTP_MODE" == "no-headers" ]]; then
	printf 'gh: unexpected end of JSON input SECRET-ERROR\n' >&2
	exit 1
fi
if [[ "$GH_HTTP_MODE" == "multiple" ]]; then
	printf 'HTTP/1.1 100 Continue\r\nX-GitHub-Request-Id: DEAD:BEEF\r\n\r\n'
fi
if [[ "$GH_HTTP_MODE" == "unknown" ]]; then
	printf 'HTTP/2.0 SECRET-STATUS\nCoNtEnT-TyPe: SECRET-TYPE\nX-GitHub-Request-Id: SECRET-ID\n\n'
elif [[ "$GH_HTTP_MODE" == *"error" ]]; then
	printf 'HTTP/2.0 502 Bad Gateway\r\nContent-Type: text/html; charset=utf-8\r\nX-GitHub-Request-Id: ABCD:1234:DEAD:BEEF\r\nAuthorization: Bearer SECRET-AUTH\r\nSet-Cookie: SECRET-COOKIE\r\nLocation: https://example.invalid/?token=SECRET-URL\r\n\r\nSECRET-BODY'
	printf 'gh: unexpected end of JSON input SECRET-ERROR\n' >&2
	exit 1
else
	printf 'HTTP/2.0 200 OK\r\nCoNtEnT-TyPe: Application/JSON; charset=utf-8\r\nX-GitHub-Request-Id: ABCD:1234:DEAD:BEEF\r\nSet-Cookie: SECRET-COOKIE\r\n\r\n'
fi
[[ "$GH_HTTP_MODE" != "empty" ]] || exit 0
printf '{"artifacts":[{"id":24,"name":"forge-coordinator-R_1","expired":false}],"ignored":"SECRET-BODY"}\n'
GH
chmod +x "${test_root}/http-bin/gh"
for http_mode in success multiple unknown empty no-headers exact-error legacy-error; do
	http_dir="${test_root}/http-${http_mode}"
	mkdir -p "$http_dir"
	printf 'original-db\n' >"${http_dir}/tasks.db"
	GH_HTTP_MODE="$http_mode" GH_CALL_LOG="${http_dir}.log" \
		PATH="${test_root}/http-bin:${test_root}/bin:${jq_dir}:/usr/bin:/bin" \
		bash "$STATE_HELPER" restore "$http_dir" owner/repo R_1 >"${http_dir}.out" 2>"${http_dir}.err"
	[[ ! -s "${http_dir}.out" ]]
	if grep -q 'SECRET-' "${http_dir}.err"; then
		printf 'FAIL HTTP diagnostics leaked a non-allowlisted field (%s)\n' "$http_mode" >&2
		exit 1
	fi
	[[ ! -f "${http_dir}/.restore-empty-init" && ! -f "${http_dir}/state.zip" ]]
	case "$http_mode" in
	success | multiple | unknown)
		[[ "$(<"${http_dir}/tasks.db")" == "durable-db" ]]
		[[ ! -f "${http_dir}/.restore-deferred" ]]
		[[ "$(grep -c '^api ' "${http_dir}.log")" -eq 2 ]]
		;;
	*)
		[[ "$(<"${http_dir}/tasks.db")" == "original-db" ]]
		[[ -f "${http_dir}/.restore-deferred" ]]
		[[ "$(grep -c '^api ' "${http_dir}.log")" -eq "$([[ "$http_mode" == "legacy-error" ]] && printf 2 || printf 1)" ]]
		! grep -q '/zip' "${http_dir}.log"
		;;
	esac
done
grep -q 'gh_version=2.92.0 gh_exit=0 http_status=200 content_type=json request_id=ABCD:1234:DEAD:BEEF captured_body_bytes=97$' "${test_root}/http-success.err"
grep -q 'http_status=200 content_type=json request_id=ABCD:1234:DEAD:BEEF' "${test_root}/http-multiple.err"
grep -q 'gh_version=unknown gh_exit=0 http_status=unknown content_type=unknown request_id=unknown' "${test_root}/http-unknown.err"
grep -q 'gh_exit=0 http_status=200 content_type=json request_id=ABCD:1234:DEAD:BEEF captured_body_bytes=0$' "${test_root}/http-empty.err"
grep -q 'gh_exit=1 http_status=unknown content_type=unknown request_id=unknown captured_body_bytes=0$' "${test_root}/http-no-headers.err"
grep -q 'phase=exact-name-inventory gh_version=2.92.0 gh_exit=1 http_status=502 content_type=html request_id=ABCD:1234:DEAD:BEEF captured_body_bytes=11$' "${test_root}/http-exact-error.err"
grep -q 'phase=legacy-inventory gh_version=2.92.0 gh_exit=1 http_status=502 content_type=html request_id=ABCD:1234:DEAD:BEEF captured_body_bytes=11$' "${test_root}/http-legacy-error.err"

# Cleanup plans are read-only. Apply keeps the protected checkpoint and newest
# fallback, deleting only older exact-name artifacts.
mkdir -p "${test_root}/cleanup-bin"
cat >"${test_root}/cleanup-bin/gh" <<'GH'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"$GH_CALL_LOG"
if [[ "$*" == *"actions/artifacts?name=forge-coordinator-1&per_page=100"* ]]; then
	printf '%s\n' '{"total_count":3,"artifacts":[{"id":30,"name":"forge-coordinator-1","created_at":"2026-09-20T03:00:00Z","expired":false,"size_in_bytes":300},{"id":20,"name":"forge-coordinator-1","created_at":"2026-09-20T02:00:00Z","expired":false,"size_in_bytes":200},{"id":10,"name":"forge-coordinator-1","created_at":"2026-09-20T01:00:00Z","expired":false,"size_in_bytes":100},{"id":9,"name":"forge-coordinator-other","created_at":"2026-09-20T00:00:00Z","expired":false,"size_in_bytes":900}]}'
	exit 0
fi
if [[ "$*" == *"--method DELETE repos/owner/repo/actions/artifacts/10"* ]]; then
	exit 0
fi
# Direct protected-ID lookups (GH#38492): 5 and 99 are gone, 40 is a live
# exact-name upload the listing has not caught up with, 41 has another name.
case "$*" in
"api repos/owner/repo/actions/artifacts/5" | "api repos/owner/repo/actions/artifacts/99")
	printf 'gh: Not Found (HTTP 404)\n' >&2
	exit 1
	;;
"api repos/owner/repo/actions/artifacts/40")
	printf '%s\n' '{"id":40,"name":"forge-coordinator-1","expired":false}'
	exit 0
	;;
"api repos/owner/repo/actions/artifacts/41")
	printf '%s\n' '{"id":41,"name":"forge-coordinator-other","expired":false}'
	exit 0
	;;
esac
exit 64
GH
chmod +x "${test_root}/cleanup-bin/gh"
: >"${test_root}/cleanup-plan.log"
GH_CALL_LOG="${test_root}/cleanup-plan.log" PATH="${test_root}/cleanup-bin:${jq_dir}:/usr/bin:/bin" \
	bash "$STATE_HELPER" cleanup-plan owner/repo 1 30 >"${test_root}/cleanup-plan-output"
grep -q 'total=3 retained=2 candidates=1 bytes=100 protected=30 fallback=20' "${test_root}/cleanup-plan-output"
if grep -q -- '--method DELETE' "${test_root}/cleanup-plan.log"; then
	printf 'FAIL cleanup plan performed a deletion\n' >&2
	exit 1
fi
: >"${test_root}/cleanup-apply.log"
GH_CALL_LOG="${test_root}/cleanup-apply.log" PATH="${test_root}/cleanup-bin:${jq_dir}:/usr/bin:/bin" \
	bash "$STATE_HELPER" cleanup-apply owner/repo 1 30 >"${test_root}/cleanup-apply-output"
grep -q -- '--method DELETE repos/owner/repo/actions/artifacts/10' "${test_root}/cleanup-apply.log"
if grep -qE 'artifacts/(20|30)$' "${test_root}/cleanup-apply.log"; then
	printf 'FAIL cleanup apply deleted a retained checkpoint\n' >&2
	exit 1
fi
if GH_CALL_LOG="${test_root}/cleanup-invalid.log" PATH="${test_root}/cleanup-bin:${jq_dir}:/usr/bin:/bin" \
	bash "$STATE_HELPER" cleanup-apply owner/repo 1 99 >/dev/null 2>&1; then
	printf 'FAIL cleanup accepted a missing protected checkpoint\n' >&2
	exit 1
fi
# A wrong-name protected ID that does exist is still an integrity failure.
if GH_CALL_LOG="${test_root}/cleanup-wrong-name.log" PATH="${test_root}/cleanup-bin:${jq_dir}:/usr/bin:/bin" \
	bash "$STATE_HELPER" cleanup-apply owner/repo 1 41 >/dev/null 2>&1; then
	printf 'FAIL cleanup accepted a protected ID with another artifact name\n' >&2
	exit 1
fi
# GH#38492: an older run's upload already pruned by a newer run, or a live
# upload missing from the listing, is a no-op that deletes nothing.
for missing_case in "5:superseded" "40:not_listed"; do
	: >"${test_root}/cleanup-missing.log"
	if ! GH_CALL_LOG="${test_root}/cleanup-missing.log" PATH="${test_root}/cleanup-bin:${jq_dir}:/usr/bin:/bin" \
		bash "$STATE_HELPER" cleanup-apply owner/repo 1 "${missing_case%%:*}" >"${test_root}/cleanup-missing-output" 2>/dev/null; then
		printf 'FAIL cleanup failed for benign missing protected checkpoint %s\n' "$missing_case" >&2
		exit 1
	fi
	grep -q "deleted=0 stop=protected_${missing_case##*:}" "${test_root}/cleanup-missing-output"
	if grep -q -- '--method DELETE' "${test_root}/cleanup-missing.log"; then
		printf 'FAIL cleanup deleted artifacts without a verified protected checkpoint (%s)\n' "$missing_case" >&2
		exit 1
	fi
done

# A large backlog is pruned oldest page first, bounded by the per-run deletion
# cap, and an isolated DELETE failure does not stop the run.
mkdir -p "${test_root}/backlog-bin"
cat >"${test_root}/backlog-bin/gh" <<'GH'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"$GH_CALL_LOG"
if [[ "$*" == *"--method DELETE"* ]]; then
	if [[ "$*" == *"/artifacts/5" ]]; then
		printf 'HTTP 500: server error\n' >&2
		exit 1
	fi
	exit 0
fi
if [[ "$*" =~ \&page=([0-9]+) ]]; then
	jq -n --argjson page "${BASH_REMATCH[1]}" \
		'{total_count: 250, artifacts: ([range(([250 - ($page * 100), 0] | max) + 1; 250 - (($page - 1) * 100) + 1)] | reverse | map({id: ., name: "forge-coordinator-1", created_at: ((1788220800 + .) | todate), expired: false, size_in_bytes: 10}))}'
	exit 0
fi
exit 64
GH
chmod +x "${test_root}/backlog-bin/gh"
: >"${test_root}/backlog.log"
GH_CALL_LOG="${test_root}/backlog.log" PATH="${test_root}/backlog-bin:${jq_dir}:/usr/bin:/bin" \
	AIDEVOPS_COORDINATOR_CLEANUP_MAX_DELETES=120 AIDEVOPS_COORDINATOR_CLEANUP_DELETE_DELAY=0 \
	bash "$STATE_HELPER" cleanup-apply owner/repo 1 250 >"${test_root}/backlog-output" 2>"${test_root}/backlog-err"
grep -q 'total=250 retained=2 .*deleted=120 skipped=0 failed=1 pages_failed=0 stop=delete_cap' "${test_root}/backlog-output"
[[ "$(grep -c -- '--method DELETE' "${test_root}/backlog.log")" -eq 121 ]]
grep -q -- '--method DELETE repos/owner/repo/actions/artifacts/1$' "${test_root}/backlog.log"
grep -q -- '--method DELETE repos/owner/repo/actions/artifacts/121$' "${test_root}/backlog.log"
if grep -qE 'DELETE .*artifacts/(122|249|250)$' "${test_root}/backlog.log"; then
	printf 'FAIL bounded cleanup exceeded its cap or deleted a retained checkpoint\n' >&2
	exit 1
fi
page3_line="$(awk '/page=3/ { print NR; exit }' "${test_root}/backlog.log")"
delete_line="$(awk '/--method DELETE/ { print NR; exit }' "${test_root}/backlog.log")"
[[ "$page3_line" -lt "$delete_line" ]]

# Keepalive is due only for a restored checkpoint at or past the age threshold.
keepalive_dir="${test_root}/keepalive"
mkdir -p "$keepalive_dir"
[[ "$(PATH="${jq_dir}:/usr/bin:/bin" bash "$STATE_HELPER" keepalive-due "$keepalive_dir" 10)" == "due=false" ]]
printf '2020-01-01T00:00:00Z\n' >"${keepalive_dir}/.restore-created-at"
keepalive_out="$(PATH="${jq_dir}:/usr/bin:/bin" bash "$STATE_HELPER" keepalive-due "$keepalive_dir" 10)"
grep -qx 'due=true' <<<"$keepalive_out"
date -u +%Y-%m-%dT%H:%M:%SZ >"${keepalive_dir}/.restore-created-at"
keepalive_out="$(PATH="${jq_dir}:/usr/bin:/bin" bash "$STATE_HELPER" keepalive-due "$keepalive_dir" 10)"
grep -qx 'due=false' <<<"$keepalive_out"
touch "${keepalive_dir}/.restore-deferred"
printf '2020-01-01T00:00:00Z\n' >"${keepalive_dir}/.restore-created-at"
[[ "$(PATH="${jq_dir}:/usr/bin:/bin" bash "$STATE_HELPER" keepalive-due "$keepalive_dir" 10)" == "due=false" ]]

printf 'PASS forge event workflow is targeted, repository-bound, and repair scans are manual only\n'
