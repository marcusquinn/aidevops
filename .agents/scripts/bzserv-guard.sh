#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Marcus Quinn
# Standalone: the root-owned launchd copy must never source user-writable code.
set -euo pipefail
export PATH=/usr/bin:/bin:/usr/sbin:/sbin LC_ALL=C
umask 077
label=sh.aidevops.bzserv-guard
store="/private/var/db/$label"
plist="/Library/LaunchDaemons/$label.plist"
service=system/com.backblaze.bzserv
binary=/Applications/Backblaze.app/Contents/MacOS/bzserv

# macOS top's MEM includes compressed memory. CMPRS is not additive.
sample() {
	local data
	data="$(top -l 1 -stats pid,command,mem,cmprs)" || return 1
	awk '
	function mib(v, unit) {
		sub(/[+-]$/, "", v)
		if (v !~ /^[0-9]+([.][0-9]+)?[BKMGTP]$/) return -1
		unit = substr(v,length(v))
		return int((v+0) * 1024 ^ (index("BKMGTP",unit)-3))
	}
	BEGIN { backup="bzserv"; events="fseventsd"; missing="unknown unknown unknown" }
	$1 ~ /^[0-9]+$/ && ($2==backup || $2==events) {
		name=$2
		if (++seen[name]==1 && NF==4 && mib($3)>=0 && mib($4)>=0)
			row[name]=$1 " " mib($3) " " mib($4)
		else row[name]=""
	}
	END {
		print (row[backup] ? row[backup] : missing), (row[events] ? row[events] : missing)
	}' <<<"$data" || return 1
	return 0
}

worker_state() {
	local status
	# Match helpers as well as the parent. A failed query is not idle.
	if pgrep -ix 'bzrestore.*|bzdownloader.*|backblaze resto.*|bzupdate.*|bzinstaller.*' >/dev/null; then
		printf 'protected\n'
	elif [[ "$?" != 1 ]]; then
		printf 'unknown\n'
	elif pgrep -ix 'bztransmit.*' >/dev/null; then
		printf 'upload\n'
	else
		status=$?
		if [[ "$status" == 1 ]]; then printf 'idle\n'; else printf 'unknown\n'; fi
	fi
	return 0
}

observe() {
	local row
	row="$(sample)" || return 1
	read -r pid mem compressed fs_pid fs_mem fs_compressed <<<"$row" || return 1
	workers="$(worker_state)"
	printf -v report 'bzserv_pid=%s bzserv_mib=%s bzserv_compressed_mib=%s fseventsd_pid=%s fseventsd_mib=%s fseventsd_compressed_mib=%s transfer=%s' \
		"$pid" "$mem" "$compressed" "$fs_pid" "$fs_mem" "$fs_compressed" "$workers"
	if [[ "$mem" != unknown ]] && ((mem > 8192)); then report+=" bzserv_high"; fi
	if [[ "$fs_mem" != unknown ]] && ((fs_mem > 2048)); then report+=" fseventsd_high"; fi
	return 0
}

managed_pid() {
	local job id owner path
	job="$(launchctl print "$service")" || return 1
	id="$(awk -v exe="$binary" '
		$1=="pid" && $2=="=" && $3~/^[1-9][0-9]*$/ {pid=$3}
		$1=="program" && $3==exe {ok=1}
		$1=="properties" && /keepalive/ {keep=1}
		END {if (ok && keep && pid) print pid; else exit 1}
	' <<<"$job")" || return 1
	read -r owner path < <(ps -p "$id" -o uid=,comm=) || return 1
	[[ "$owner" == 0 && "$path" == "$binary" ]] || return 1
	printf '%s\n' "$id"
	return 0
}

record() {
	local message="$1"
	logger -t "$label" "$label $message"
	return 0
}

recover() {
	local next current
	current="$(worker_state)"
	[[ "$(managed_pid)" == "$pid" && ( "$current" == idle || ( "$current" == upload && "$allow_upload" == yes ) ) ]] || {
		record "deferred: identity or worker state changed"
		return 0
	}
	# Commit cooldown before signalling. Target launchd, never a recycled PID.
	printf '%s\n' "$now" >"$store/attempt.new"
	mv -f "$store/attempt.new" "$store/attempt"
	record "requesting graceful restart pid=$pid footprint_mib=$mem transfer=$current"
	launchctl kill SIGTERM "$service" || { record "signal failed"; return 1; }
	for _ in {1..15}; do
		sleep 1
		next="$(managed_pid)" || continue
		if [[ "$next" != "$pid" ]]; then
			record "restarted pid=$next; verify next backup"
			return 0
		fi
	done
	record "restart not verified; check Backblaze manually"
	return 1
}

tick() {
	local now prior=0 previous=0 since=0 attempt=0 report allow_upload=no
	[[ "$EUID" == 0 && "$0" == "$store/guard" && "$(stat -f '%u:%Lp' "$store")" == 0:700 ]] || return 1
	# launchd serialises ticks; a missing or stale observation breaks the streak.
	now="$(date +%s)"
	if [[ -f "$store/last" ]]; then read -r previous prior since <"$store/last"; fi
	if [[ -f "$store/attempt" ]]; then read -r attempt <"$store/attempt"; fi
	[[ "$previous $prior $since $attempt" =~ ^[0-9]+([[:space:]][0-9]+){3}$ ]] || return 1
	observe || { record "telemetry unavailable"; return 1; }
	record "$report"
	if [[ "$pid" == unknown || "$mem" == unknown ]] || ((mem <= 8192)); then pid=0; fi
	case "$workers" in
	idle) ;;
	upload) if [[ ! -f "$store/allow-long-upload" ]]; then pid=0; fi ;;
	*) pid=0 ;;
	esac
	if ((pid != previous || now - prior < 240 || now - prior > 420)); then since=$now; fi
	printf '%s %s %s\n' "$pid" "$now" "$since" >"$store/last.new"
	mv -f "$store/last.new" "$store/last"
	if ((pid && now - since >= 240 && now - attempt >= 21600)); then
		if [[ "$workers" == idle ]]; then
			recover
		elif ((now - since >= 3600)); then
			allow_upload=yes
			recover
		fi
	fi
	return 0
}

install_guard() {
	local mode="$1"
	[[ "$mode" == idle || "$mode" == --allow-long-upload ]] || return 1
	[[ "$EUID" == 0 && ! -e "$store" && ! -L "$store" && ! -e "$plist" && ! -L "$plist" ]] || {
		printf 'Requires admin and a fresh installation; refusing to overwrite existing files.\n' >&2
		return 1
	}
	managed_pid >/dev/null || { printf 'Expected Backblaze KeepAlive service not found.\n' >&2; return 1; }
	mkdir -m 700 "$store"
	if [[ "$mode" == --allow-long-upload ]]; then : >"$store/allow-long-upload"; fi
	install -m 500 -o root -g wheel "$0" "$store/guard"
	cat >"$store/job.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<plist version="1.0"><dict>
<key>Label</key><string>$label</string>
<key>ProgramArguments</key><array>
<string>/bin/bash</string><string>-p</string><string>$store/guard</string><string>tick</string>
</array>
<key>StartInterval</key><integer>300</integer>
<key>RunAtLoad</key><true/>
</dict></plist>
EOF
	plutil -lint "$store/job.plist"
	command -v launchctl >/dev/null || return 1
	install -m 644 -o root -g wheel "$store/job.plist" "$plist"
	launchctl bootstrap system "$plist"
	launchctl print "system/$label" >/dev/null
	printf 'Registered %s; check the first observation in the unified log.\n' "$label"
	return 0
}

[[ "$(uname -s)" == Darwin ]] || exit 1
case "${1:-report}" in
report) observe; printf '%s\n' "$report" ;;
install) install_guard "${2:-idle}" ;;
tick) tick ;;
*) printf 'Usage: bzserv-guard.sh [report|install [--allow-long-upload]]\n' >&2; exit 1 ;;
esac
