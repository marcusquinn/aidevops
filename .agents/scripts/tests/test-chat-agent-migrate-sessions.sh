#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Marcus Quinn
set -euo pipefail

helper="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/chat-agent-helper.sh"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
export HOME="$tmp" XDG_CONFIG_HOME="$tmp/config" XDG_DATA_HOME="$tmp/data space"
export CHAT_AGENT_RUNTIME_SWITCH_HELPER="$tmp/import.sh" RECORD="$tmp/args"
config="$XDG_CONFIG_HOME/aidevops/chat-agent"
data="$HOME/.aidevops/.agent-workspace/chat-agent/team-ai"
state="$data/state.json"
db="$XDG_DATA_HOME/opencode/opencode.db"
mkdir -p "$config" "$data" "$(dirname "$db")"
printf '{}\n' >"$config/team-ai.json"
cat >"$CHAT_AGENT_RUNTIME_SWITCH_HELPER" <<'STUB'
printf '%s\n' "$@" >"$RECORD"
exit "${IMPORT_STATUS:-0}"
STUB

migrate() {
	bash "$helper" migrate-sessions team-ai "$@"
	return 0
}

reject() {
	if bash "$helper" migrate-sessions "$@"; then
		printf 'Unexpected success: %s\n' "$*" >&2
		return 1
	fi
	[[ ! -e "$RECORD" ]] || return 1
	return 0
}

migrate
[[ ! -e "$RECORD" ]]
printf '{"rooms":{"inactive":{"sessionId":null}}}\n' >"$state"
migrate
[[ ! -e "$RECORD" ]]

printf '%s\n' '{"rooms":{"a":{"sessionId":"ses_a"},"b":{"sessionId":"ses_b"},"duplicate":{"sessionId":"ses_a"}}}' >"$state"
reject '../invalid'
reject team-ai --unknown
reject team-ai --source
reject team-ai --source "$tmp/missing"
roots=(--session ses_a --session ses_b)
family=("${roots[@]}" --session ses_child --session ses_grandchild)
migrate
printf '%s\n' migrate-history "${roots[@]}" | diff -u - "$RECORD"
[[ ! -e "$db" ]]

python3 - "$db" <<'PY'
import sqlite3
import sys

with sqlite3.connect(sys.argv[1]) as db:
    db.execute("CREATE TABLE session(id TEXT PRIMARY KEY, parent_id TEXT)")
    db.executemany("INSERT INTO session VALUES (?, ?)", [
        ("ses_a", None), ("ses_b", "ses_a"), ("ses_child", "ses_b"),
        ("ses_grandchild", "ses_child"), ("ses_other", None),
    ])
PY
migrate
printf '%s\n' migrate-history "${family[@]}" | diff -u - "$RECORD"
migrate --no-children
printf '%s\n' migrate-history "${roots[@]}" | diff -u - "$RECORD"
archive="$tmp/V1 archive #1.db"
mv "$db" "$archive"
migrate --dry-run --source "$archive" --include-children
printf '%s\n' migrate-history --dry-run --source "$archive" "${family[@]}" | diff -u - "$RECORD"
status=0
IMPORT_STATUS=17 bash "$helper" migrate-sessions team-ai || status=$?
[[ "$status" == 17 ]]
printf 'chat-agent session migration passed\n'
