#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
# GH#40782 runtime probe: real gnome-keyring + real gh (Ubuntu 24.04), run under
# dbus-run-session. Token is a fake placeholder; no network credential is used.
# Parked research artifact (GH#40806): not maintained, not a CI gate. See README.md.
set -u
# Linux container only (README.md): sha256sum, timeout, busctl and /proc below
# are intentional, so their portability-scanner hits carry ignore comments.
if [[ "$(uname)" != "Linux" ]]; then
	printf 'probe.sh runs only inside the Ubuntu container; see README.md\n' >&2
	exit 2
fi
SRC=/src/.agents/scripts
XDG_RUNTIME_DIR="/tmp/xdg-$(id -u)"
export XDG_RUNTIME_DIR
mkdir -p "$XDG_RUNTIME_DIR"
chmod 700 "$XDG_RUNTIME_DIR"
mkdir -p "$HOME/.config/gh" "$HOME/.aidevops/.agent-workspace/tmp" "$HOME/.aidevops/logs"
MON="$XDG_RUNTIME_DIR/dbus-monitor.log"
MARKER="$HOME/.aidevops/.agent-workspace/tmp/keychain-locked.marker"
FAKE_TOKEN="fake-gh40782-placeholder"
PW="probe-password"
MON_PID=""

section() { printf '\n=== %s\n' "$1"; }
mon_start() {
	: >"$MON"
	dbus-monitor --session \
		"type='method_call',interface='org.freedesktop.Secret.Prompt'" \
		"type='method_call',interface='org.freedesktop.Secret.Item',member='GetSecret'" \
		"type='method_call',interface='org.freedesktop.Secret.Service',member='GetSecrets'" \
		"type='method_call',interface='org.freedesktop.Secret.Service',member='Unlock'" \
		>"$MON" 2>/dev/null &
	MON_PID=$!
	sleep 0.7
}
mon_stop() {
	sleep 0.7
	kill "$MON_PID" 2>/dev/null
	wait "$MON_PID" 2>/dev/null
	printf 'dbus counts: Prompt=%s Unlock=%s item_reads=%s service_reads=%s\n' \
		"$(grep -c 'member=Prompt$' "$MON")" "$(grep -c 'member=Unlock$' "$MON")" \
		"$(grep -c 'member=GetSecret$' "$MON")" "$(grep -c 'member=GetSecrets$' "$MON")"
}
ss() { busctl --user --no-pager "$@"; }
locked_state() { ss get-property org.freedesktop.secrets /org/freedesktop/secrets/collection/login org.freedesktop.Secret.Collection Locked 2>&1; }
lock_keyring() { ss call org.freedesktop.secrets /org/freedesktop/secrets org.freedesktop.Secret.Service Lock ao 1 /org/freedesktop/secrets/collection/login >/dev/null; }
start_unlocked() {
	printf '%s' "$PW" | gnome-keyring-daemon --replace --unlock --components=secrets >/dev/null 2>&1
	sleep 1
	gnome-keyring-daemon --start --components=secrets >/dev/null 2>&1
	sleep 0.5
}
kr_pid() { pgrep -n -u "$(id -u)" -x gnome-keyring-d; }
kr_rss_kb() { awk '/^VmRSS:/ {print $2}' "/proc/$(kr_pid)/status"; }

section "environment"
. /etc/os-release
printf 'os=%s %s bash=%s\n' "$NAME" "$VERSION_ID" "$BASH_VERSION"
gnome-keyring-daemon --version | head -n 1
gh --version | head -n 1

section "start gnome-keyring with an unlocked login collection"
start_unlocked
ss call org.freedesktop.DBus /org/freedesktop/DBus org.freedesktop.DBus NameHasOwner s org.freedesktop.secrets
printf 'login Locked: %s\n' "$(locked_state)"

section "keyring-backed gh token (go-keyring attributes, fake value)"
printf '%s' "$FAKE_TOKEN" | secret-tool store --label "gh:github.com ''" service gh:github.com username ''
printf '%s' "$FAKE_TOKEN" | secret-tool store --label "gh:github.com 'tester'" service gh:github.com username tester
cat >"$HOME/.config/gh/hosts.yml" <<'EOF'
github.com:
    users:
        tester:
    git_protocol: https
    user: tester
EOF
if [[ "$(gh auth token 2>/dev/null)" == "$FAKE_TOKEN" ]]; then echo "gh auth token reads the keyring: yes"; else echo "gh auth token reads the keyring: NO"; fi

# Recording gh shim: logs a short hash of the GH_TOKEN each call receives.
# shell-portability: ignore next (Linux container; covers the sha256sum calls below)
mkdir -p /tmp/bin
cat >/tmp/bin/gh <<'EOF'
#!/usr/bin/env bash
if [[ -n "${GH_TOKEN:-}" ]]; then h=$(printf '%s' "$GH_TOKEN" | sha256sum | cut -c1-8); else h=none; fi
printf '%s %s\n' "$h" "$1" >>/tmp/gh-calls.log
exec /usr/bin/gh "$@"
EOF
chmod +x /tmp/bin/gh
FAKE_HASH=$(printf '%s' "$FAKE_TOKEN" | sha256sum | cut -c1-8)
OTHER_HASH=$(printf '%s' "per-call-token" | sha256sum | cut -c1-8)

section "A. bug baseline: locked collection, unguarded gh call"
lock_keyring
printf 'login Locked: %s\n' "$(locked_state)"
mon_start
timeout 15 gh api /zen >/dev/null 2>&1
printf 'unguarded gh rc=%s\n' "$?"
mon_stop

section "B. merge routine with the locked collection (guarded)"
rm -f "$MARKER"
mon_start
# shell-portability: ignore next
out=$(timeout 60 bash "$SRC/pulse-merge-routine.sh" --repo example/repo 2>&1)
rc=$?
mon_stop
printf 'merge-routine rc=%s marker=%s\n' "$rc" "$([[ -f "$MARKER" ]] && echo present || echo absent)"
printf 'WARN lines mentioning skipping without prompting: %s\n' "$(printf '%s\n' "$out" | grep -c 'skipping cycle without prompting')"
printf '%s\n' "$out" | grep -m 2 'skipping cycle without prompting'
printf '%s\n' "$out" | grep -c 'refusing unauthenticated API access' | sed 's/^/unauthenticated-refusal lines: /'

section "B2. second run inside the backoff window"
mon_start
# shell-portability: ignore next
out=$(timeout 60 bash "$SRC/pulse-merge-routine.sh" --repo example/repo 2>&1)
rc=$?
mon_stop
printf 'merge-routine rc=%s WARN lines=%s\n' "$rc" "$(printf '%s\n' "$out" | grep -c 'skipping cycle without prompting')"

section "B3. pulse-wrapper cycle with the locked collection"
rm -f "$MARKER"
mon_start
# shell-portability: ignore next
timeout 120 bash "$SRC/pulse-wrapper.sh" >/tmp/pulse-wrapper.out 2>&1
rc=$?
mon_stop
printf 'pulse-wrapper rc=%s\n' "$rc"
printf 'pulse.log WARN lines: %s\n' "$(grep -c 'skipping cycle without prompting' "$HOME/.aidevops/logs/pulse.log" 2>/dev/null || echo 0)"
grep -m 2 'skipping cycle without prompting' "$HOME/.aidevops/logs/pulse.log" 2>/dev/null
idx="$HOME/.aidevops/logs/pulse-cycle-index.jsonl"
if [[ -f "$idx" ]]; then
	tail -n 1 "$idx" | jq -c '{outcome: (.outcome // .cycle_state.outcome), blocker: (.blocker // .cycle_state.blocker)}' 2>/dev/null || tail -n 1 "$idx"
else
	echo "no cycle index written"
	tail -n 15 /tmp/pulse-wrapper.out
	tail -n 15 "$HOME/.aidevops/logs/pulse-wrapper.log" 2>/dev/null
fi

WLOG="$HOME/.aidevops/logs/pulse-wrapper.log"
IB="$SRC/pulse-idle-backoff-helper.sh"

section "B4. idle backoff active, pulse repo in scope, locked collection"
rm -f "$MARKER" "$HOME/.aidevops/logs/pulse-wrapper-last-run.ts"
: >"$WLOG"
for i in 1 2 3 4 5 6 7 8; do bash "$IB" record-cycle idle >/dev/null 2>&1; done
date +%s >"$HOME/.aidevops/logs/pulse-wrapper-last-run.ts"
bash "$IB" should-skip "$(date +%s)"
mon_start
# shell-portability: ignore next
PULSE_SCOPE_REPOS=example/repo timeout 120 bash "$SRC/pulse-wrapper.sh" >/tmp/pulse-wrapper-b4.out 2>&1
rc=$?
mon_stop
printf 'pulse-wrapper rc=%s\n' "$rc"
printf 'probe skipped for locked store: %s\n' "$(grep -c 'skipping availability probe while the credential store is locked' "$WLOG")"
printf 'availability gh probe attempted: %s\n' "$(grep -c -E 'Idle available-work check|Idle backoff bypass|availability remains unknown' "$WLOG")"
printf 'idle-backoff cycle skip lines: %s\n' "$(grep -c 'Idle backoff: skipping cycle' "$WLOG")"
bash "$IB" reset >/dev/null 2>&1
rm -f "$HOME/.aidevops/logs/pulse-wrapper-last-run.ts"

section "B5. busy instance lock (routines-only tick), locked collection"
rm -f "$MARKER" "$HOME/.aidevops/logs/worker-bus-relay.log"
: >"$WLOG"
mkdir -p "$HOME/.aidevops/logs/pulse-wrapper.lockdir"
sleep 600 &
HOLDER=$!
printf '%s\n' "$HOLDER" >"$HOME/.aidevops/logs/pulse-wrapper.lockdir/pid"
mon_start
# shell-portability: ignore next
timeout 120 bash "$SRC/pulse-wrapper.sh" >/tmp/pulse-wrapper-b5.out 2>&1
rc=$?
mon_stop
printf 'pulse-wrapper rc=%s\n' "$rc"
printf 'busy short-circuit lines: %s\n' "$(grep -c -E 'another instance running|Pulse already running|Another pulse instance holds' "$WLOG")"
grep -m 3 -E 'another instance running|Pulse already running|Another pulse instance holds|Routines-only' "$WLOG"
printf 'busy-tick WARN lines in pulse.log: %s\n' "$(grep -c 'pulse-wrapper: Linux Secret Service keyring is locked' "$HOME/.aidevops/logs/pulse.log")"
printf 'routines-only pass lines: %s\n' "$(grep -c 'Routines-only pass' "$WLOG")"
printf 'relay started: %s\n' "$([[ -s "$HOME/.aidevops/logs/worker-bus-relay.log" ]] && echo yes || echo no)"
printf 'marker after busy tick: %s\n' "$([[ -f "$MARKER" ]] && echo present || echo absent)"
kill "$HOLDER" 2>/dev/null
wait "$HOLDER" 2>/dev/null
rm -rf "$HOME/.aidevops/logs/pulse-wrapper.lockdir"

section "C. unlocked: per-call keyring reads without token-once (baseline)"
start_unlocked
printf 'login Locked: %s\n' "$(locked_state)"
rm -f "$MARKER" /tmp/gh-calls.log
mon_start
PATH="/tmp/bin:$PATH" bash -c '
	source "'"$SRC"'/background-keychain-helper.sh"
	background_keyring_cycle_ready probe && echo "gate: ready"
	for i in 1 2 3 4 5; do gh api /zen >/dev/null 2>&1; done
'
mon_stop

section "C2. unlocked: token-once"
rm -f /tmp/gh-calls.log
mon_start
PATH="/tmp/bin:$PATH" bash -c '
	source "'"$SRC"'/background-keychain-helper.sh"
	background_keyring_cycle_ready probe && background_gh_token_once
	declare -F gh >/dev/null && echo "token-once: gh wrapper active in this shell"
	for i in 1 2 3 4 5; do gh api /zen >/dev/null 2>&1; done
	GH_TOKEN=per-call-token gh api /zen >/dev/null 2>&1
	printf "child env token vars: %s\n" "$(bash -c env | grep -c -E "^(GH_TOKEN|GITHUB_TOKEN|_BKC_GH_TOKEN)=")"
	bash -c "declare -F gh >/dev/null && echo child-gh-function: yes || echo child-gh-function: no"
	sh -c "env" | grep -q -F "'"$FAKE_TOKEN"'" && echo "token value in child env: yes" || echo "token value in child env: no"
'
mon_stop
printf 'gh calls: wrapper_injected=%s per_call_override=%s no_env_value=%s\n' \
	"$(grep -c "^$FAKE_HASH api" /tmp/gh-calls.log)" \
	"$(grep -c "^$OTHER_HASH api" /tmp/gh-calls.log)" \
	"$(grep -c '^none api' /tmp/gh-calls.log)"

section "D. service stopped but activatable (post-OOM state)"
pkill -u "$(id -u)" -x gnome-keyring-d
sleep 1
rm -f "$MARKER"
mon_start
bash -c 'source "'"$SRC"'/background-keychain-helper.sh"; background_keyring_cycle_ready probe; echo "gate rc=$?"' 2>&1
mon_stop
if kr_pid >/dev/null; then echo "daemon auto-started by probe: yes"; else echo "daemon auto-started by probe: no"; fi

section "E. cron-like env without a session bus"
rm -f "$MARKER"
env -u DBUS_SESSION_BUS_ADDRESS -u XDG_RUNTIME_DIR bash -c 'source "'"$SRC"'/background-keychain-helper.sh"; background_keyring_cycle_ready cron; echo "gate rc=$?"'

section "E2. stale session bus address (socket gone)"
rm -f "$MARKER"
env -u XDG_RUNTIME_DIR DBUS_SESSION_BUS_ADDRESS=unix:path=/nonexistent/bus bash -c 'source "'"$SRC"'/background-keychain-helper.sh"; background_keyring_cycle_ready stale; echo "gate rc=$?"'
printf 'marker after stale-bus gate: %s\n' "$([[ -f "$MARKER" ]] && echo present || echo absent)"

section "F. file-backed token with a locked collection"
start_unlocked
lock_keyring
printf 'login Locked: %s\n' "$(locked_state)"
mkdir -p /tmp/ghfile
printf 'github.com:\n    oauth_token: placeholder\n    user: tester\n' >/tmp/ghfile/hosts.yml
rm -f "$MARKER"
GH_CONFIG_DIR=/tmp/ghfile bash -c 'source "'"$SRC"'/background-keychain-helper.sh"; background_keyring_cycle_ready file; echo "gate rc=$?"'

section "G. gnome-keyring version advisory"
bash "$SRC/background-keychain-helper.sh" advisory
adv="$HOME/.aidevops/advisories/gnome-keyring-session-leak.advisory"
[[ -f "$adv" ]] && { echo "advisory written:"; cat "$adv"; } || echo "advisory: not written"
GH_CONFIG_DIR=/tmp/ghfile bash "$SRC/background-keychain-helper.sh" advisory
[[ -f "$adv" ]] && echo "advisory after file-backed: still present" || echo "advisory after file-backed: removed"
bash "$SRC/background-keychain-helper.sh" advisory

section "H. leak growth and memory monitor"
start_unlocked
r0=$(kr_rss_kb)
for i in $(seq 1 1500); do secret-tool lookup service gh:github.com username tester >/dev/null 2>&1; done
r1=$(kr_rss_kb)
printf 'gnome-keyring RSS kB: before=%s after_1500_reads=%s delta=%s\n' "$r0" "$r1" "$((r1 - r0))"
bash "$SRC/memory-pressure-monitor.sh"
printf 'monitor rc=%s\n' "$?"
printf 'keyring findings at default threshold: %s\n' "$(grep -c 'Secret Service provider' "$HOME/.aidevops/logs/memory-pressure.log" 2>/dev/null || true)"
bash "$SRC/memory-pressure-monitor.sh" --status 2>/dev/null | grep 'Keyring RSS'
n=1500
while [[ "$(kr_rss_kb)" -lt 71680 && "$n" -lt 14000 ]]; do
	for i in $(seq 1 500); do secret-tool lookup service gh:github.com username tester >/dev/null 2>&1; done
	n=$((n + 500))
done
printf 'gnome-keyring RSS kB after %s reads: %s\n' "$n" "$(kr_rss_kb)"
KEYRING_RSS_WARN_MB=64 bash "$SRC/memory-pressure-monitor.sh"
printf 'monitor (threshold 64 MB) rc=%s\n' "$?"
grep 'Secret Service provider' "$HOME/.aidevops/logs/memory-pressure.log" | tail -n 1
env -u DBUS_SESSION_BUS_ADDRESS -u XDG_RUNTIME_DIR KEYRING_RSS_WARN_MB=64 MEMORY_COOLDOWN_SECS=30 bash "$SRC/memory-pressure-monitor.sh"
printf 'no-bus pgrep fallback findings total: %s\n' "$(grep -c 'Secret Service provider' "$HOME/.aidevops/logs/memory-pressure.log")"
