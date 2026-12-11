#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
#
# resource-hotspots-helper.sh — read-only, system-wide resource hotspot report.
#
# Usage: resource-hotspots-helper.sh [report] [--seconds N] [--top N] [--json]
#
# - CPU is the CPU-time delta between two samples N seconds apart (default 5),
#   not instantaneous %CPU.
# - Memory is physical footprint (macOS `top -stats pid,mem`; Linux PSS, then
#   RSS), not ps RSS (which overstated OpenCode TUIs by about 8x).
# - Processes are grouped by application; OpenCode/Claude PIDs are mapped to
#   their session via `aidevops sessions list --json` plus the process cwd.
# - Host signals: load, user/sys CPU split, swap, memory pressure, thermal
#   state, Spotlight-enabled external/backup volumes. Unavailable -> "unknown".
# - Findings are labelled runaway | heavy-but-expected | info with a suggested
#   action. Never kills anything; never needs sudo. Only the executable name is
#   reported, never command-line arguments.

set -euo pipefail

SECONDS_WINDOW=5
TOP_N=10
JSON_OUT=0
RUNAWAY_CPU="${AIDEVOPS_HOTSPOT_RUNAWAY_CPU:-80}"      # sustained % of one core
RUNAWAY_MEM_MB="${AIDEVOPS_HOTSPOT_RUNAWAY_MEM_MB:-8192}"
HEAVY_CPU="${AIDEVOPS_HOTSPOT_HEAVY_CPU:-25}"
HEAVY_MEM_MB="${AIDEVOPS_HOTSPOT_HEAVY_MEM_MB:-1024}"
UNKNOWN="unknown"
OS_LINUX="Linux"
OS_MAC="Darwin"
OS_NAME="$(uname -s)"
WORK_DIR=""

usage() {
	cat <<'USAGE'
Usage: resource-hotspots-helper.sh [report] [--seconds N] [--top N] [--json]

Read-only system-wide hotspot report (sustained CPU, physical footprint,
app groups, OpenCode/Claude session mapping, host signals). Kills nothing.
USAGE
	return 0
}

cleanup() {
	if [[ -n "$WORK_DIR" && -d "$WORK_DIR" ]]; then
		rm -rf "$WORK_DIR"
	fi
	return 0
}

# Print one sample: pid<TAB>cpu_seconds<TAB>rss_kb<TAB>tty<TAB>exe
_sample_processes() {
	ps -axo pid=,tty=,cputime=,rss=,comm= 2>/dev/null | awk '
	function secs(t,   d, n, p, s) {
		d = 0
		if (index(t, "-") > 0) { split(t, a, "-"); d = a[1]; t = a[2] }
		n = split(t, p, ":")
		if (n == 3) s = p[1] * 3600 + p[2] * 60 + p[3]
		else if (n == 2) s = p[1] * 60 + p[2]
		else s = p[1]
		return d * 86400 + s
	}
	{
		pid = $1; tty = $2; cpu = secs($3); rss = $4
		exe = $5
		for (i = 6; i <= NF; i++) exe = exe " " $i
		if (substr(exe, 1, 1) == "/") { n = split(exe, parts, "/"); exe = parts[n] }
		printf "%s\t%.2f\t%s\t%s\t%s\n", pid, cpu, rss, tty, exe
	}'
	return 0
}

# Print host CPU split sample from /proc/stat: total<TAB>user<TAB>sys
_linux_cpu_sample() {
	awk '/^cpu / { u = $2 + $3; s = $4 + $7 + $8; t = 0; for (i = 2; i <= 9; i++) t += $i; print t "\t" u "\t" s; exit }' /proc/stat 2>/dev/null || true
	return 0
}

# macOS: pid<TAB>footprint_mb from top; also writes CPU split to $1.cpu
_macos_footprint() {
	local out_prefix="$1"
	local raw
	raw="$(top -l 1 -stats pid,mem -n 5000 2>/dev/null || true)"
	printf '%s\n' "$raw" | awk -F: '/^CPU usage/ { print $2 }' >"${out_prefix}.cpu"
	printf '%s\n' "$raw" | awk '
	$1 ~ /^[0-9]+$/ && NF >= 2 {
		v = $2; gsub(/[+-]$/, "", v)
		u = v; sub(/^[0-9.]+/, "", u); sub(/[A-Za-z]+$/, "", v)
		m = v + 0
		if (u == "K") m = m / 1024
		else if (u == "G") m = m * 1024
		else if (u == "B" || u == "") m = m / 1048576
		printf "%s\t%.1f\n", $1, m
	}'
	return 0
}

# Linux: PSS (MB) for one pid if readable, else empty
_linux_pss_mb() {
	local pid="$1"
	local f="/proc/${pid}/smaps_rollup"
	if [[ -r "$f" ]]; then
		awk '/^Pss:/ { printf "%.1f", $2 / 1024; exit }' "$f" 2>/dev/null || true
	fi
	return 0
}

_pid_cwd() {
	local pid="$1"
	local cwd=""
	if [[ -d /proc/self ]]; then
		cwd="$(readlink "/proc/${pid}/cwd" 2>/dev/null || true)"
	elif command -v lsof >/dev/null 2>&1; then
		cwd="$(lsof -a -d cwd -p "$pid" -Fn 2>/dev/null | awk '/^n/ { sub(/^n/, ""); print; exit }' || true)"
	fi
	if [[ -n "$cwd" ]]; then
		printf '%s\n' "$cwd"
	fi
	return 0
}

# Resolve only the named directory, never enumerate its contents. Missing or
# inaccessible paths (including a process exiting) leave the scope unknown.
_canonical_dir() {
	local path="$1"
	[[ "$path" == /* && -d "$path" ]] || return 0
	(cd -P -- "$path" && pwd -P) 2>/dev/null || true
	return 0
}

# Build processes.tsv: pid cpu% mem_mb mem_src tty exe
_collect_processes() {
	local s1="${WORK_DIR}/s1" s2="${WORK_DIR}/s2" fp="${WORK_DIR}/fp"
	local cpu1="" cpu2=""
	: >"$fp"
	_sample_processes >"$s1"
	if [[ "$OS_NAME" == "$OS_LINUX" ]]; then cpu1="$(_linux_cpu_sample)"; fi
	sleep "$SECONDS_WINDOW"
	_sample_processes >"$s2"
	if [[ "$OS_NAME" == "$OS_LINUX" ]]; then
		cpu2="$(_linux_cpu_sample)"
		printf '%s\n%s\n' "$cpu1" "$cpu2" >"${WORK_DIR}/linux.cpu"
	elif [[ "$OS_NAME" == "$OS_MAC" ]]; then
		_macos_footprint "${WORK_DIR}/mac" >"$fp"
	fi

	# Join: delta cpu seconds / window -> percent of one core.
	awk -F'\t' -v win="$SECONDS_WINDOW" -v os="$OS_NAME" '
		FILENAME == ARGV[1] { c1[$1] = $2; next }
		FILENAME == ARGV[2] { c2[$1] = $2; rss[$1] = $3; tty[$1] = $4; exe[$1] = $5; next }
		{ fp[$1] = $2 }
		END {
			for (p in c2) {
				if (!(p in c1)) continue
				d = c2[p] - c1[p]; if (d < 0) d = 0
				cpu = d / win * 100
				if (os == "Darwin" && (p in fp)) { mem = fp[p]; src = "footprint" }
				else { mem = rss[p] / 1024; src = "rss" }
				printf "%s\t%.1f\t%.1f\t%s\t%s\t%s\n", p, cpu, mem, src, tty[p], exe[p]
			}
		}' "$s1" "$s2" "$fp" | sort -t$'\t' -k2,2nr >"${WORK_DIR}/procs.raw"

	if [[ "$OS_NAME" == "$OS_LINUX" ]]; then
		# Upgrade RSS to PSS for the heaviest candidates (top by CPU and by RSS).
		local pid cpu mem src tty exe pss
		local cand
		cand="$(sort -t$'\t' -k3,3nr "${WORK_DIR}/procs.raw" | awk -F'\t' 'NR <= 60 { print $1 }')"
		cand="${cand}"$'\n'"$(awk -F'\t' 'NR <= 30 { print $1 }' "${WORK_DIR}/procs.raw")"
		: >"${WORK_DIR}/procs.tsv"
		while IFS=$'\t' read -r pid cpu mem src tty exe; do
			pss=""
			if [[ $'\n'"$cand"$'\n' == *$'\n'"$pid"$'\n'* ]]; then
				pss="$(_linux_pss_mb "$pid")"
			fi
			if [[ -n "$pss" ]]; then mem="$pss"; src="pss"; fi
			printf '%s\t%s\t%s\t%s\t%s\t%s\n' "$pid" "$cpu" "$mem" "$src" "$tty" "$exe" >>"${WORK_DIR}/procs.tsv"
		done <"${WORK_DIR}/procs.raw"
	else
		cp "${WORK_DIR}/procs.raw" "${WORK_DIR}/procs.tsv"
	fi
	return 0
}

# Registry JSON (array) or "[]"
_registry_json() {
	local out=""
	if command -v aidevops >/dev/null 2>&1; then
		out="$(timeout 15 aidevops sessions list --json 2>/dev/null || true)"
	fi
	if [[ -n "$out" ]] && printf '%s' "$out" | jq -e 'type == "array"' >/dev/null 2>&1; then
		printf '%s' "$out" | jq -c '[.[] | {pid, title, repo, status, kind, session_id}]'
	else
		printf '[]'
	fi
	return 0
}

# Build agents.json: OpenCode/Claude PIDs mapped to sessions
_collect_agents() {
	local registry pid cpu mem src tty exe cwd cwd_base interactive canonical_cwd
	local worktree_base repo_parent
	worktree_base="$(_canonical_dir "${AIDEVOPS_WORKTREE_BASE_DIR:-${HOME}/Git/_worktrees}")"
	repo_parent=""
	if [[ -n "$worktree_base" && "$worktree_base" != / ]]; then
		repo_parent="$(_canonical_dir "${worktree_base%/*}/")"
	fi
	registry="$(_registry_json)"
	: >"${WORK_DIR}/agents.ndjson"
	: >"${WORK_DIR}/broad-root-pids.ndjson"
	while IFS=$'\t' read -r pid cpu mem src tty exe; do
		case "$exe" in
		*opencode* | claude*) ;;
		*) continue ;;
		esac
		interactive=false
		case "$tty" in
		"?" | "??" | "-" | "") ;;
		*) interactive=true ;;
		esac
		cwd="$(_pid_cwd "$pid")"
		cwd_base=""
		if [[ -n "$cwd" ]]; then cwd_base="$(basename "$cwd")"; fi
		# Keep full paths local to classification; only PIDs enter the report join.
		if [[ "$exe" == *opencode* && "$interactive" == true ]]; then
			canonical_cwd="$(_canonical_dir "$cwd")"
			if [[ -n "$canonical_cwd" && "$canonical_cwd" != / &&
				("$canonical_cwd" == "$worktree_base" || "$canonical_cwd" == "$repo_parent") ]]; then
				printf '%s\n' "$pid" >>"${WORK_DIR}/broad-root-pids.ndjson"
			fi
		fi
		jq -nc --argjson reg "$registry" --arg pid "$pid" --arg exe "$exe" \
			--arg cwd "${cwd_base:-$UNKNOWN}" --argjson tui "$interactive" \
			--argjson cpu "$cpu" --argjson mem "$mem" '
			($reg | map(select((.pid | tostring) == $pid)) | first) as $s
			| {pid: ($pid | tonumber), exe: $exe, kind: (if $tui then "tui" else "worker" end),
			   cpu_pct: $cpu, mem_mb: $mem, cwd: $cwd,
			   registered: ($s != null),
			   title: ($s.title // "unregistered"), repo: ($s.repo // $cwd),
			   state: ($s.status // $UNKNOWN_STATE)}' --arg UNKNOWN_STATE "$UNKNOWN" >>"${WORK_DIR}/agents.ndjson" 2>/dev/null || true
	done <"${WORK_DIR}/procs.tsv"
	return 0
}

_host_signals() {
	local load="$UNKNOWN" user="$UNKNOWN" sys="$UNKNOWN" swap="$UNKNOWN" pressure="$UNKNOWN" thermal="$UNKNOWN" spot="[]"
	if [[ -r /proc/loadavg ]]; then
		load="$(awk '{ print $1 " " $2 " " $3 }' /proc/loadavg)"
	else
		load="$(sysctl -n vm.loadavg 2>/dev/null | tr -d '{}' | awk '{ print $1 " " $2 " " $3 }' || true)"
	fi
	[[ -n "$load" ]] || load="$UNKNOWN"

	if [[ "$OS_NAME" == "$OS_LINUX" && -s "${WORK_DIR}/linux.cpu" ]]; then
		local split
		split="$(awk -F'\t' 'NR == 1 { t1 = $1; u1 = $2; s1 = $3 } NR == 2 { dt = $1 - t1; if (dt > 0) printf "%.1f %.1f", ($2 - u1) / dt * 100, ($3 - s1) / dt * 100 }' "${WORK_DIR}/linux.cpu")"
		if [[ -n "$split" ]]; then user="${split% *}"; sys="${split#* }"; fi
		swap="$(awk '/^SwapTotal/ { t = $2 } /^SwapFree/ { f = $2 } END { if (t > 0) printf "%.0fMB used of %.0fMB", (t - f) / 1024, t / 1024; else print "none" }' /proc/meminfo 2>/dev/null || true)"
		[[ -n "$swap" ]] || swap="$UNKNOWN"
		pressure="$(awk '/^some/ { for (i = 2; i <= NF; i++) if ($i ~ /^avg10=/) { sub(/avg10=/, "", $i); print "some avg10=" $i "%"; exit } }' /proc/pressure/memory 2>/dev/null || true)"
		[[ -n "$pressure" ]] || pressure="$UNKNOWN"
	elif [[ "$OS_NAME" == "$OS_MAC" ]]; then
		if [[ -s "${WORK_DIR}/mac.cpu" ]]; then
			user="$(awk -F'[ %,]+' '{ for (i = 1; i <= NF; i++) if ($i == "user") { print $(i - 1); exit } }' "${WORK_DIR}/mac.cpu")"
			sys="$(awk -F'[ %,]+' '{ for (i = 1; i <= NF; i++) if ($i == "sys") { print $(i - 1); exit } }' "${WORK_DIR}/mac.cpu")"
			[[ -n "$user" ]] || user="$UNKNOWN"
			[[ -n "$sys" ]] || sys="$UNKNOWN"
		fi
		swap="$(sysctl -n vm.swapusage 2>/dev/null | awk '{ print $6 " used of " $3 }' || true)"
		[[ -n "$swap" ]] || swap="$UNKNOWN"
		pressure="$(memory_pressure -Q 2>/dev/null | awk -F': ' '/free percentage/ { print $2 " free"; exit }' || true)"
		[[ -n "$pressure" ]] || pressure="$UNKNOWN"
		thermal="$(pmset -g therm 2>/dev/null | awk '/CPU_Speed_Limit|Thermal|thermal/ { gsub(/^[ \t]+/, ""); printf "%s; ", $0 }' || true)"
		thermal="${thermal%; }"
		[[ -n "$thermal" ]] || thermal="$UNKNOWN"
		spot="$(mdutil -as 2>/dev/null | awk '
			/^\// { v = $0; sub(/:$/, "", v); next }
			/Indexing enabled/ && v ~ /^\/(Volumes|System\/Volumes\/Data\/Volumes)/ { print v }
		' | jq -R . | jq -sc . 2>/dev/null || true)"
		[[ -n "$spot" ]] || spot="[]"
	fi
	jq -nc --arg load "$load" --arg user "$user" --arg sys "$sys" --arg swap "$swap" \
		--arg pressure "$pressure" --arg thermal "$thermal" --argjson spot "$spot" \
		'{load_avg: $load, cpu_user_pct: $user, cpu_sys_pct: $sys, swap: $swap,
		  memory_pressure: $pressure, thermal: $thermal, spotlight_external_volumes: $spot}'
	return 0
}

_build_report() {
	local host agents procs_json broad_root_pids
	host="$(_host_signals)"
	broad_root_pids="$(jq -sc '.' "${WORK_DIR}/broad-root-pids.ndjson")"
	agents="$(jq -sc '.' "${WORK_DIR}/agents.ndjson" 2>/dev/null || printf '[]')"
	[[ -n "$agents" ]] || agents="[]"
	procs_json="$(jq -R -s -c '
		split("\n") | map(select(length > 0) | split("\t")) |
		map({pid: (.[0] | tonumber), cpu_pct: (.[1] | tonumber), mem_mb: (.[2] | tonumber),
		     mem_source: .[3], tty: .[4], exe: .[5]})' "${WORK_DIR}/procs.tsv")"

	jq -nc --argjson procs "$procs_json" --argjson agents "$agents" --argjson host "$host" \
		--argjson broad "$broad_root_pids" \
		--argjson top "$TOP_N" --argjson win "$SECONDS_WINDOW" \
		--argjson rcpu "$RUNAWAY_CPU" --argjson rmem "$RUNAWAY_MEM_MB" \
		--argjson hcpu "$HEAVY_CPU" --argjson hmem "$HEAVY_MEM_MB" --arg os "$OS_NAME" '
		"WindowServer" as $ws | "OpenCode" as $oc | "info" as $info | "cpu " as $c | "mem " as $m |
		($agents | map(select(.kind == "tui" and (.exe | test("opencode")) and .cpu_pct >= $rcpu)
			| select(.pid as $pid | $broad | index($pid))) | map(.pid)) as $busy_broad |
		def app($e):
			if ($e | test("Brave|brave")) then "Brave"
			elif ($e | test("^(mds|mdworker|mds_stores|mdworker_shared)$")) then "Spotlight"
			elif ($e | test("^(bztransmit|bzserv|bzfilelist|bzbmenu)")) then "Backblaze"
			elif ($e | test("opencode")) then $oc
			elif ($e | test("^claude")) then "Claude"
			elif ($e == $ws) then $ws
			elif ($e | test("^(fseventsd|kernel_task)$")) then $e
			else $e end;
		def expected($a): ($a | IN("Brave", "Spotlight", "Backblaze", $oc, "Claude", $ws));
		def lbl($cpu; $mem; $a):
			if $cpu >= $rcpu or $mem >= $rmem then "runaway"
			elif ($cpu >= $hcpu or $mem >= $hmem) and expected($a) then "heavy-but-expected"
			else $info end;
		def action($l; $a):
			if $a == $oc and ($busy_broad | length) > 0 then "Inspect individual OpenCode sessions; see broad-root session guidance before taking action"
			elif $l == "runaway" then "Inspect " + $a + "; quit or restart it if the load is not intended"
			elif $l == "heavy-but-expected" then "No action unless sustained; " + $a + " is a long-running app"
			else "None" end;
		($procs | map(. + {app: app(.exe)})) as $p
		| ($p | group_by(.app) | map({app: .[0].app, processes: length,
			cpu_pct: (map(.cpu_pct) | add), mem_mb: (map(.mem_mb) | add)})) as $groups
		| {
			generated: (now | todate), os: $os, window_seconds: $win,
			cpu_note: "sustained CPU = CPU-time delta over window; 100 = one core",
			host: $host,
			processes: ($p | sort_by(-.cpu_pct) | .[0:$top] | map(. + {label: lbl(.cpu_pct; .mem_mb; .app)})),
			processes_by_memory: ($p | sort_by(-.mem_mb) | .[0:$top] | map(. + {label: lbl(.cpu_pct; .mem_mb; .app)})),
			app_groups: ($groups | sort_by(-.cpu_pct) | .[0:$top] | map(. + {label: lbl(.cpu_pct; .mem_mb; .app)})),
			app_groups_by_memory: ($groups | sort_by(-.mem_mb) | .[0:$top] | map(. + {label: lbl(.cpu_pct; .mem_mb; .app)})),
			agent_sessions: $agents
		  }
		| .findings = (
			((.app_groups + .app_groups_by_memory) | unique_by(.app) | map(select(.label != $info)
				| {scope: "app", name: .app, label: .label, cpu_pct, mem_mb, action: action(.label; .app)}))
			+ (.agent_sessions | map(select(.pid as $pid | $busy_broad | index($pid))
				| {scope: "session", name: (.exe + " pid " + (.pid | tostring) + " at a multi-project root"),
				   label: lbl(.cpu_pct; .mem_mb; $oc), cpu_pct, mem_mb,
				   action: "Sustained high CPU at a broad root: check possible file-watcher churn and concurrent worktree dependency materialisation; this does not prove wasted work or a specific watcher backend. Start in a single project on the next natural launch. See .agents/scripts/headless-runtime-invoke.sh for the legacy watcher tradeoff and .agents/scripts/worktree-helper-add.sh for dependency clone/reconcile; do not bypass reconciliation, set flags, restart sessions or throttle workers."}))
			+ (.agent_sessions | map(select(.kind == "tui" and (.registered | not))
				| select(.pid as $pid | ($busy_broad | index($pid)) == null)
				| {scope: "session", name: (.exe + " pid " + (.pid | tostring) + " in " + .cwd),
				   label: $info, cpu_pct, mem_mb,
				   action: "Interactive TUI not in the session registry (restored tab?); close it if unused"}))
			+ ((.host.cpu_sys_pct | tonumber? // null) as $s | (.host.cpu_user_pct | tonumber? // null) as $u
				| if $s != null and $u != null and $s > 25 and $s > $u then
					[{scope: "host", name: "cpu split", label: $info, cpu_pct: $s, mem_mb: 0,
					  action: "High sys share suggests fork/exec churn; check top writers/spawners"}] else [] end)
			+ (if (.host.spotlight_external_volumes | length) > 0 then
				[{scope: "host", name: "Spotlight on external volumes", label: $info, cpu_pct: 0, mem_mb: 0,
				  action: "Disable with mdutil -i off on backup/external volumes"}] else [] end))'
	return 0
}

_render_text() {
	local report="$1"
	printf '%s' "$report" | jq -r '
		"cpu " as $c | "mem " as $m |
		def pad($n): (if type == "number" then ((. * 10 | round) / 10) else . end) | tostring | (. + (" " * $n))[0:$n];
		"Resource hotspots (" + .os + ", " + (.window_seconds | tostring) + "s window; CPU 100 = one core)",
		"",
		"Host: load " + .host.load_avg + " | cpu user " + .host.cpu_user_pct + "% sys " + .host.cpu_sys_pct + "%",
		"      swap " + .host.swap + " | memory pressure " + .host.memory_pressure,
		"      thermal " + .host.thermal,
		"      spotlight external volumes: " + (if (.host.spotlight_external_volumes | length) == 0 then "none/unknown" else (.host.spotlight_external_volumes | join(", ")) end),
		"",
		"Top processes by sustained CPU:",
		"  PID      CPU%   MEM(MB) SRC       LABEL               APP/EXE",
		(.processes[] | "  " + (.pid | pad(8)) + (.cpu_pct | pad(6)) + " " + (.mem_mb | pad(8)) + (.mem_source | pad(10)) + (.label | pad(20)) + .app + " (" + .exe + ")"),
		"",
		"Top processes by memory:",
		(.processes_by_memory[] | "  " + (.pid | pad(8)) + (.cpu_pct | pad(6)) + " " + (.mem_mb | pad(8)) + (.mem_source | pad(10)) + (.label | pad(20)) + .app + " (" + .exe + ")"),
		"",
		"App groups (by CPU):",
		(.app_groups[] | "  " + (.app | pad(22)) + $c + (.cpu_pct | pad(7)) + $m + (.mem_mb | pad(9)) + "procs " + (.processes | pad(5)) + .label),
		"",
		"App groups (by memory):",
		(.app_groups_by_memory[] | "  " + (.app | pad(22)) + $c + (.cpu_pct | pad(7)) + $m + (.mem_mb | pad(9)) + "procs " + (.processes | pad(5)) + .label),
		"",
		"OpenCode/Claude sessions:",
		(if (.agent_sessions | length) == 0 then "  none found" else
			(.agent_sessions[] | "  pid " + (.pid | pad(8)) + .kind + " " + (.state | pad(8)) + $c + (.cpu_pct | pad(6)) + $m + (.mem_mb | pad(8)) + (.title) + " [" + .repo + "]") end),
		"",
		"Findings:",
		(if (.findings | length) == 0 then "  none" else
			(.findings[] | "  [" + .label + "] " + .scope + ": " + .name + " -> " + .action) end)'
	return 0
}

_parse_args() {
	local -a args=("$@")
	local i=0 arg val
	while [[ $i -lt ${#args[@]} ]]; do
		arg="${args[$i]}"
		case "$arg" in
		report) ;;
		--seconds | --top)
			i=$((i + 1))
			val="${args[$i]:-}"
			if [[ ! "$val" =~ ^[0-9]+$ || "$val" -lt 1 ]]; then
				printf 'Error: %s needs a positive integer\n' "$arg" >&2
				return 1
			fi
			if [[ "$arg" == "--seconds" ]]; then SECONDS_WINDOW="$val"; else TOP_N="$val"; fi
			;;
		--json) JSON_OUT=1 ;;
		-h | --help | help)
			usage
			exit 0
			;;
		*)
			printf 'Error: unknown argument: %s\n' "$arg" >&2
			usage >&2
			return 1
			;;
		esac
		i=$((i + 1))
	done
	return 0
}

main() {
	_parse_args "$@" || return 1
	if ! command -v jq >/dev/null 2>&1; then
		printf 'Error: jq is required\n' >&2
		return 1
	fi
	WORK_DIR="$(mktemp -d)"
	trap cleanup EXIT
	_collect_processes
	_collect_agents
	local report
	report="$(_build_report)"
	if [[ "$JSON_OUT" -eq 1 ]]; then
		printf '%s\n' "$report" | jq .
	else
		_render_text "$report"
	fi
	return 0
}

main "$@"
