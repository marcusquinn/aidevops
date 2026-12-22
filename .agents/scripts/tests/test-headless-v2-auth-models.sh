#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Marcus Quinn
# Regression tests for GH#43488:
# - V2 headless worker + canary legacy auth import for non-Anthropic API-key
#   providers (opencode-go) while keeping Anthropic plugin-managed and enforcing
#   single-provider trust boundaries.
# - V2 models-dev:* kv catalog sync into worker/template/canary DBs.
# - Validated OPENCODE_MODELS_PATH handling and sandbox passthrough.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

PASS=0
FAIL=0
SANDBOX=$(mktemp -d)
SANDBOX=$(cd "$SANDBOX" && pwd -P)
trap 'rm -rf "$SANDBOX"' EXIT

_pass() {
	PASS=$((PASS + 1))
	printf '  PASS: %s\n' "$1"
	return 0
}

_fail() {
	FAIL=$((FAIL + 1))
	printf '  FAIL: %s\n' "$1" >&2
	return 0
}

# Source shared libs inside an isolated HOME/V2 root for each test group.
_load_libs() {
	# shellcheck source=../shared-constants.sh
	source "${SCRIPT_DIR}/shared-constants.sh"
	# shellcheck source=../headless-runtime-lib.sh
	source "${SCRIPT_DIR}/headless-runtime-lib.sh"
	# shellcheck source=../headless-runtime-database.sh
	source "${SCRIPT_DIR}/headless-runtime-database.sh"
	# shellcheck source=../headless-runtime-canary.sh
	source "${SCRIPT_DIR}/headless-runtime-canary.sh"
	_headless_private_workload_enabled() {
		[[ "${AIDEVOPS_PRIVATE_WORKLOAD:-0}" == "1" ]]
	}
	return 0
}

_create_v2_shared_db() {
	local db_path="$1"
	local catalog_val="${2:-v9-catalog-fresh}"
	mkdir -p "$(dirname "$db_path")"
	sqlite3 "$db_path" <<SQL
CREATE TABLE project (id TEXT PRIMARY KEY, worktree TEXT NOT NULL);
CREATE TABLE session_v2 (id TEXT PRIMARY KEY, project_id TEXT NOT NULL, directory TEXT NOT NULL);
CREATE TABLE migration (id TEXT PRIMARY KEY, applied_at INTEGER NOT NULL);
CREATE TABLE credential (id TEXT PRIMARY KEY, provider TEXT NOT NULL, value TEXT NOT NULL);
CREATE TABLE kv (key TEXT PRIMARY KEY, value TEXT NOT NULL, time_created INTEGER NOT NULL, time_updated INTEGER NOT NULL);
INSERT INTO migration (id, applied_at) VALUES ('20260805200742_import_legacy_credentials', 1700000000);
INSERT INTO migration (id, applied_at) VALUES ('20260901000000_other_migration', 1700000001);
INSERT INTO kv (key, value, time_created, time_updated) VALUES ('models-dev:v9:catalog', '${catalog_val}', 1700000010, 1700000020);
INSERT INTO kv (key, value, time_created, time_updated) VALUES ('user:private_pref', 'never-copy', 1700000010, 1700000020);
PRAGMA user_version = 42;
SQL
	return 0
}

_has_import_marker() {
	local db_path="$1"
	local count=""
	count=$(sqlite3 "$db_path" "SELECT COUNT(*) FROM migration WHERE id = '20260805200742_import_legacy_credentials';" 2>/dev/null || printf '0')
	[[ "$count" == "1" ]] && return 0
	return 1
}

_test_auth_import_matrix() {
	local test_root="${SANDBOX}/auth-matrix"
	local shared_db="${test_root}/shared.db"
	_create_v2_shared_db "$shared_db"

	local res=""
	res=$(
		export AIDEVOPS_OPENCODE_PROFILE=v2
		_load_libs

		# Case 1: scoped opencode-go API key deletes import marker
		d1="${test_root}/w-go"
		mkdir -p "${d1}/opencode"
		cp "$shared_db" "${d1}/opencode/opencode.db"
		printf '{"opencode-go":{"type":"api","key":"dummy-go-key"}}\n' >"${d1}/opencode/auth.json"
		_prepare_worker_v2_auth_import "$d1" "opencode-go" >/dev/null
		! _has_import_marker "${d1}/opencode/opencode.db" || exit 11

		# Case 2: openai oauth via wrapper still deletes marker
		d2="${test_root}/w-oai-oauth"
		mkdir -p "${d2}/opencode"
		cp "$shared_db" "${d2}/opencode/opencode.db"
		printf '{"openai":{"type":"oauth","refresh":"r","access":"a","expires":1}}\n' >"${d2}/opencode/auth.json"
		_prepare_worker_openai_import "$d2" >/dev/null
		! _has_import_marker "${d2}/opencode/opencode.db" || exit 12

		# Case 3: openai api deletes marker
		d3="${test_root}/w-oai-api"
		mkdir -p "${d3}/opencode"
		cp "$shared_db" "${d3}/opencode/opencode.db"
		printf '{"openai":{"type":"api","key":"dummy-oai"}}\n' >"${d3}/opencode/auth.json"
		_prepare_worker_v2_auth_import "$d3" "openai" >/dev/null
		! _has_import_marker "${d3}/opencode/opencode.db" || exit 13

		# Case 4: anthropic oauth and api keep marker (plugin-managed)
		d4="${test_root}/w-anth"
		mkdir -p "${d4}/opencode"
		cp "$shared_db" "${d4}/opencode/opencode.db"
		printf '{"anthropic":{"type":"api","key":"dummy-anth"}}\n' >"${d4}/opencode/auth.json"
		_prepare_worker_v2_auth_import "$d4" "anthropic" >/dev/null
		_has_import_marker "${d4}/opencode/opencode.db" || exit 14

		# Case 5: unscoped multi-key auth.json rejected
		d5="${test_root}/w-multi"
		mkdir -p "${d5}/opencode"
		cp "$shared_db" "${d5}/opencode/opencode.db"
		printf '{"opencode-go":{"type":"api","key":"k1"},"anthropic":{"type":"oauth","access":"a"}}\n' >"${d5}/opencode/auth.json"
		_prepare_worker_v2_auth_import "$d5" "opencode-go" >/dev/null
		_has_import_marker "${d5}/opencode/opencode.db" || exit 15

		# Case 6: non-openai oauth rejected
		d6="${test_root}/w-go-oauth"
		mkdir -p "${d6}/opencode"
		cp "$shared_db" "${d6}/opencode/opencode.db"
		printf '{"opencode-go":{"type":"oauth","access":"a"}}\n' >"${d6}/opencode/auth.json"
		_prepare_worker_v2_auth_import "$d6" "opencode-go" >/dev/null
		_has_import_marker "${d6}/opencode/opencode.db" || exit 16

		# Case 7: symlinked auth.json rejected
		d7="${test_root}/w-sym"
		mkdir -p "${d7}/opencode"
		cp "$shared_db" "${d7}/opencode/opencode.db"
		ln -s "${d1}/opencode/auth.json" "${d7}/opencode/auth.json"
		_prepare_worker_v2_auth_import "$d7" "opencode-go" >/dev/null
		_has_import_marker "${d7}/opencode/opencode.db" || exit 17

		printf 'OK'
	) || res="ERR:$?"
	if [[ "$res" == "OK" ]]; then
		_pass "_prepare_worker_v2_auth_import handles opencode-go/openai and enforces trust boundaries"
	else
		_fail "_prepare_worker_v2_auth_import failed: $res"
	fi
	return 0
}

_test_models_kv_and_canary_seed() {
	local test_root="${SANDBOX}/kv-seed"
	local v2_root="${test_root}/v2-root"
	local shared_db="${v2_root}/data/opencode/opencode.db"
	local tmpl_db="${test_root}/cache/template.db"
	_create_v2_shared_db "$shared_db" "v9-catalog-5-6"

	local res=""
	res=$(
		export HOME="${test_root}/home"
		export AIDEVOPS_OPENCODE_PROFILE=v2
		export AIDEVOPS_OPENCODE_V2_ROOT="$v2_root"
		export AIDEVOPS_WORKER_DB_TEMPLATE="$tmpl_db"
		mkdir -p "$HOME"
		_load_libs

		# 1. Worker schema init copies models-dev:* kv rows (and excludes private_pref) + stores template
		worker_db="${test_root}/worker/opencode/opencode.db"
		mkdir -p "$(dirname "$worker_db")"
		_initialize_worker_db_from_shared_schema "$worker_db" "$shared_db" >/dev/null
		val=$(sqlite3 "$worker_db" "SELECT value FROM kv WHERE key = 'models-dev:v9:catalog';")
		[[ "$val" == "v9-catalog-5-6" ]] || exit 21
		priv=$(sqlite3 "$worker_db" "SELECT COUNT(*) FROM kv WHERE key = 'user:private_pref';")
		[[ "$priv" == "0" ]] || exit 22
		tmpl_val=$(sqlite3 "$tmpl_db" "SELECT value FROM kv WHERE key = 'models-dev:v9:catalog';")
		[[ "$tmpl_val" == "v9-catalog-5-6" ]] || exit 23

		# 2. Simulate an older template with empty kv + update shared catalog; canary seed tops up kv and removes opencode-go import marker
		sqlite3 "$tmpl_db" "DELETE FROM kv;"
		sqlite3 "$shared_db" "UPDATE kv SET value = 'v9-catalog-5-7' WHERE key = 'models-dev:v9:catalog';"
		canary_go="${test_root}/canary-go"
		mkdir -p "${canary_go}/opencode"
		printf '{"opencode-go":{"type":"api","key":"dummy-go-key"}}\n' >"${canary_go}/opencode/auth.json"
		_seed_canary_v2_db "$canary_go" "opencode-go" >/dev/null
		! _has_import_marker "${canary_go}/opencode/opencode.db" || exit 24
		c_val=$(sqlite3 "${canary_go}/opencode/opencode.db" "SELECT value FROM kv WHERE key = 'models-dev:v9:catalog';")
		[[ "$c_val" == "v9-catalog-5-7" ]] || exit 25
		c_priv=$(sqlite3 "${canary_go}/opencode/opencode.db" "SELECT COUNT(*) FROM kv WHERE key = 'user:private_pref';")
		[[ "$c_priv" == "0" ]] || exit 26

		# 3. Canary seed for anthropic keeps legacy import marker intact
		canary_anth="${test_root}/canary-anth"
		mkdir -p "${canary_anth}/opencode"
		printf '{"anthropic":{"type":"oauth","access":"a"}}\n' >"${canary_anth}/opencode/auth.json"
		_seed_canary_v2_db "$canary_anth" "anthropic" >/dev/null
		_has_import_marker "${canary_anth}/opencode/opencode.db" || exit 27

		printf 'OK'
	) || res="ERR:$?"
	if [[ "$res" == "OK" ]]; then
		_pass "worker init, template refresh, and canary seed carry models-dev:* kv and opencode-go auth import"
	else
		_fail "models-dev kv / canary seed failed: $res"
	fi
	return 0
}

_test_models_path_validation_and_passthrough() {
	local test_root="${SANDBOX}/models-path"
	mkdir -p "$test_root"
	local valid_json="${test_root}/api.json"
	local sym_json="${test_root}/api-link.json"
	local bad_json="${test_root}/bad.json"
	local empty_json="${test_root}/empty.json"
	printf '{"anthropic":{"id":"anthropic","models":{}}}\n' >"$valid_json"
	ln -s "$valid_json" "$sym_json"
	printf 'not-valid-json\n' >"$bad_json"
	printf '{}\n' >"$empty_json"

	local res=""
	res=$(
		export AIDEVOPS_OPENCODE_PROFILE=v2
		_load_libs

		# Valid file exports resolved path and passes worker, triage, model-replay (not private)
		OPENCODE_MODELS_PATH="$valid_json"
		_configure_opencode_models_path
		[[ "${OPENCODE_MODELS_PATH:-}" == "$valid_json" ]] || exit 31
		c_worker=$(AIDEVOPS_PRIVATE_WORKLOAD=0 build_sandbox_passthrough_csv "opencode-go" "worker")
		c_triage=$(AIDEVOPS_PRIVATE_WORKLOAD=0 build_sandbox_passthrough_csv "opencode-go" "triage" 1)
		c_replay=$(AIDEVOPS_PRIVATE_WORKLOAD=0 build_sandbox_passthrough_csv "opencode-go" "model-replay" 1)
		c_priv=$(AIDEVOPS_PRIVATE_WORKLOAD=1 build_sandbox_passthrough_csv "opencode-go" "triage" 1)
		[[ ",${c_worker}," == *",OPENCODE_MODELS_PATH,"* ]] || exit 32
		[[ ",${c_triage}," == *",OPENCODE_MODELS_PATH,"* ]] || exit 33
		[[ ",${c_replay}," == *",OPENCODE_MODELS_PATH,"* ]] || exit 34
		[[ ",${c_priv}," != *",OPENCODE_MODELS_PATH,"* ]] || exit 35

		# Symlink, corrupt JSON, and empty object are rejected and unset
		OPENCODE_MODELS_PATH="$sym_json"
		_configure_opencode_models_path >/dev/null 2>&1
		[[ -z "${OPENCODE_MODELS_PATH:-}" ]] || exit 36

		OPENCODE_MODELS_PATH="$bad_json"
		_configure_opencode_models_path >/dev/null 2>&1
		[[ -z "${OPENCODE_MODELS_PATH:-}" ]] || exit 37

		OPENCODE_MODELS_PATH="$empty_json"
		_configure_opencode_models_path >/dev/null 2>&1
		[[ -z "${OPENCODE_MODELS_PATH:-}" ]] || exit 38

		printf 'OK'
	) || res="ERR:$?"
	if [[ "$res" == "OK" ]]; then
		_pass "_configure_opencode_models_path validates JSON/symlinks and sandbox passthrough respects isolation"
	else
		_fail "OPENCODE_MODELS_PATH validation/passthrough failed: $res"
	fi
	return 0
}

_test_auth_import_matrix
_test_models_kv_and_canary_seed
_test_models_path_validation_and_passthrough

printf '\nHeadless V2 auth & models catalog tests: %d passed, %d failed\n' "$PASS" "$FAIL"
[[ "$FAIL" -eq 0 ]] || exit 1
exit 0
