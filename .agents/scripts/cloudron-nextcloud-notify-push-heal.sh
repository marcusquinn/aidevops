#!/usr/bin/env bash
# aidevops: run Nextcloud notify_push beside Cloudron Nextcloud apps.
#
# The Cloudron Nextcloud package has no notify_push daemon and its nginx config is
# generated, so this runs the app's own static notify_push binary in a sidecar container
# on the `cloudron` network (it resolves `postgresql` and `redis-<app-id>` there),
# published on host loopback. A Cloudron App Proxy (io.cloudron.builtin.appproxy) gives
# it a public HTTPS origin, which `occ notify_push:setup` registers with Nextcloud.
#
# Idempotent and self-healing: run from cron. It (re)installs/enables the app, recreates
# the sidecar when credentials, the binary or the port change (a Cloudron update or
# restore can change them), and re-registers the endpoint when it differs.
#
# Config: /root/nc-notify-push/instances.conf, one line per app:
#   <app-container-id> <host-port> <https-push-origin>
set -euo pipefail

readonly CONF="${NC_NOTIFY_PUSH_CONF:-/root/nc-notify-push/instances.conf}"
readonly IMAGE="${NC_NOTIFY_PUSH_IMAGE:-alpine:3.20}"
readonly TAG="nc-notify-push"

log() {
	local msg="$1"
	logger -t "$TAG" -- "$msg"
	printf '%s\n' "$msg"
	return 0
}

occ() {
	local cid="$1"
	shift
	docker exec -u www-data "$cid" php /app/code/occ "$@"
	return $?
}

ensure_app() {
	local cid="$1"
	local state
	state=$(occ "$cid" app:list --output=json 2>/dev/null | python3 -c '
import json, sys
d = json.load(sys.stdin)
print("enabled" if "notify_push" in d.get("enabled", {}) else ("disabled" if "notify_push" in d.get("disabled", {}) else "missing"))')
	case "$state" in
	enabled) return 0 ;;
	disabled) occ "$cid" app:enable notify_push >/dev/null && log "${cid}: enabled notify_push" ;;
	*) occ "$cid" app:install notify_push >/dev/null && log "${cid}: installed notify_push" ;;
	esac
	return 0
}

# ensure_list_value <cid> <system-key> <value> <index|append>
ensure_list_value() {
	local cid="$1"
	local key="$2"
	local value="$3"
	local slot="$4"
	local list
	list=$(occ "$cid" config:system:get "$key" 2>/dev/null || true)
	if grep -qxF -- "$value" <<<"$list"; then
		return 0
	fi
	if [[ "$slot" == "append" ]]; then
		slot=$(grep -c . <<<"$list" || true)
	fi
	occ "$cid" config:system:set "$key" "$slot" --value="$value" >/dev/null
	log "${cid}: ${key}[${slot}] = ${value}"
	return 0
}

data_dir() {
	local cid="$1"
	docker inspect -f '{{range .Mounts}}{{if eq .Destination "/app/data"}}{{.Source}}{{end}}{{end}}' "$cid"
	return 0
}

heal_instance() {
	local cid="$1"
	local port="$2"
	local origin="$3"
	local short="${cid:0:8}"
	local sidecar="nc-notify-push-${short}"

	if [[ "$(docker inspect -f '{{.State.Running}}' "$cid" 2>/dev/null || true)" != "true" ]]; then
		log "${cid}: app container not running, skipped"
		return 0
	fi
	ensure_app "$cid"

	local data bin
	data=$(data_dir "$cid")
	bin="${data}/apps/notify_push/bin/x86_64/notify_push"
	if [[ ! -x "$bin" ]]; then
		log "${cid}: binary missing at ${bin}"
		return 1
	fi

	# NEXTCLOUD_URL points straight at the app container: Cloudron's nginx overwrites
	# X-Forwarded-For, which breaks notify_push's trusted-proxy check (and client IPs).
	local db_url redis_url app_ip prefix app_version bin_sha spec
	db_url=$(docker exec "$cid" printenv CLOUDRON_POSTGRESQL_URL || docker exec "$cid" printenv CLOUDRON_MYSQL_URL)
	redis_url=$(docker exec "$cid" printenv CLOUDRON_REDIS_URL)
	app_ip=$(docker inspect -f '{{(index .NetworkSettings.Networks "cloudron").IPAddress}}' "$cid")
	prefix=$(occ "$cid" config:system:get dbtableprefix || true)
	prefix="${prefix:-oc_}"
	app_version=$(grep -m1 -o '<version>[^<]*' "${data}/apps/notify_push/appinfo/info.xml" | cut -d'>' -f2)
	# Runs only on the Cloudron (Linux) host, where coreutils sha256sum is always present.
	# shell-portability: ignore next
	bin_sha=$(sha256sum "$bin" | cut -c1-64)
	# shell-portability: ignore next
	spec=$(printf '%s|%s|%s|%s|%s|%s|%s' "$db_url" "$redis_url" "$app_ip" "$prefix" "$bin_sha" "$port" "$IMAGE" | sha256sum | cut -c1-16)

	local current running
	current=$(docker inspect -f '{{index .Config.Labels "aidevops.spec"}}' "$sidecar" 2>/dev/null || true)
	running=$(docker inspect -f '{{.State.Running}}' "$sidecar" 2>/dev/null || true)
	if [[ "$current" != "$spec" || "$running" != "true" ]]; then
		docker rm -f "$sidecar" >/dev/null 2>&1 || true
		local envfile
		envfile=$(mktemp)
		chmod 600 "$envfile"
		{
			printf 'DATABASE_URL=%s\n' "$db_url"
			printf 'DATABASE_PREFIX=%s\n' "$prefix"
			printf 'REDIS_URL=%s\n' "$redis_url"
			printf 'NEXTCLOUD_URL=http://%s\n' "$app_ip"
			printf 'PORT=7867\n'
			printf 'LOG=notify_push=info\n'
		} >"$envfile"
		docker run -d --name "$sidecar" --restart unless-stopped --network cloudron \
			-p "127.0.0.1:${port}:7867" --memory 256m \
			--label "aidevops.spec=${spec}" --label "aidevops.app=${cid}" \
			--env-file "$envfile" \
			-v "${bin}:/usr/local/bin/notify_push:ro" \
			"$IMAGE" /usr/local/bin/notify_push >/dev/null
		rm -f "$envfile"
		log "${cid}: started ${sidecar} on 127.0.0.1:${port} (notify_push ${app_version})"
		sleep 3
	fi

	# Cloudron's start.sh may reset these lists on restart, so assert them every run.
	local sidecar_ip
	sidecar_ip=$(docker inspect -f '{{(index .NetworkSettings.Networks "cloudron").IPAddress}}' "$sidecar")
	ensure_list_value "$cid" trusted_domains "$app_ip" append
	ensure_list_value "$cid" trusted_proxies "$sidecar_ip" 1

	local endpoint
	endpoint=$(occ "$cid" config:app:get notify_push base_endpoint 2>/dev/null || true)
	if [[ "$endpoint" != "$origin" ]]; then
		if occ "$cid" notify_push:setup "$origin" >/tmp/"$TAG"-"$short".log 2>&1; then
			log "${cid}: registered push endpoint ${origin}"
		else
			log "${cid}: notify_push:setup ${origin} failed (see /tmp/${TAG}-${short}.log)"
			return 1
		fi
	fi
	return 0
}

main() {
	if [[ ! -f "$CONF" ]]; then
		log "config missing: ${CONF}"
		return 1
	fi
	local cid port origin rc=0
	while read -r cid port origin; do
		[[ -z "$cid" || "$cid" == \#* ]] && continue
		heal_instance "$cid" "$port" "$origin" || rc=1
	done <"$CONF"
	return "$rc"
}

main "$@"
