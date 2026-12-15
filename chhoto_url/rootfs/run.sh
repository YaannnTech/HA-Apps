#!/bin/sh
set -eu

OPTIONS=/data/options.json

# Not jq's "//": it treats false like a missing value, so a disabled option would get its default.
get_option() {
	jq -r --arg key "$1" --arg default "$2" 'if .[$key] == null then $default else .[$key] end' "$OPTIONS"
}

get_bool_option() {
	value="$(get_option "$1" "$2")"
	case "$value" in
	true | True) echo True ;;
	*) echo False ;;
	esac
}

export CHHOTO_PASSWORD
CHHOTO_PASSWORD="$(get_option password '')"
export CHHOTO_DB_URL=/data/urls.sqlite
export CHHOTO_SQLITE_USE_WAL_MODE
CHHOTO_SQLITE_USE_WAL_MODE="$(get_bool_option enable_wal_mode true)"

redirect_method="$(get_option redirect_method Permanent)"
export CHHOTO_REDIRECT_METHOD
CHHOTO_REDIRECT_METHOD="$(echo "$redirect_method" | tr '[:lower:]' '[:upper:]')"

# CHHOTO_PUBLIC_MODE is only meaningful when set to "Enable"; leave it unset otherwise.
if [ "$(get_bool_option public_mode false)" = "True" ]; then
	export CHHOTO_PUBLIC_MODE=Enable
fi

supervisor_get() {
	wget -qO- --header "Authorization: Bearer ${SUPERVISOR_TOKEN:-}" "http://supervisor$1" 2>/dev/null || true
}

supervisor_post() {
	wget -qO- -T 5 \
		--header "Authorization: Bearer ${SUPERVISOR_TOKEN:-}" \
		--header "Content-Type: application/json" \
		--post-data "$2" \
		"http://supervisor$1" >/dev/null 2>&1
}

# Host from HA's internal URL, else the host's primary IPv4, joined with this app's published port.
default_site_url() {
	port="$(supervisor_get /addons/self/info | jq -r '.data.network["4567/tcp"] // empty' 2>/dev/null || true)"
	[ -n "$port" ] || return 0

	host="$(supervisor_get /core/api/config | jq -r '.internal_url // empty' 2>/dev/null |
		sed -E 's#^[a-zA-Z]+://##; s#^(\[[^]]*\]|[^/:]+).*#\1#' || true)"
	if [ -z "$host" ]; then
		host="$(supervisor_get /network/info |
			jq -r '[.data.interfaces[] | select(.primary) | .ipv4.address[0] // empty][0] // empty | split("/")[0]' 2>/dev/null || true)"
	fi
	[ -n "$host" ] || return 0

	echo "http://${host}:${port}"
}

site_url="$(jq -r '.site_url // empty' "$OPTIONS")"
if [ -z "$site_url" ]; then
	site_url="$(default_site_url)"
	[ -z "$site_url" ] || echo "Site URL not set, defaulting to ${site_url}"
fi
if [ -n "$site_url" ]; then
	export CHHOTO_SITE_URL="$site_url"
fi

api_key="$(jq -r '.api_key // empty' "$OPTIONS")"
if [ -n "$api_key" ]; then
	export CHHOTO_API_KEY="$api_key"
fi

# Upstream generates a new session key on every start, logging everyone out; keep one in /data instead.
# Upstream reads it as URL-safe base64 without padding. Keys from app 7.9.5.1 are hex, which is also
# valid base64 (96 bytes), so they are kept.
session_key_file=/data/session_master_key
if [ ! -s "$session_key_file" ]; then
	(umask 077 && head -c 64 /dev/urandom | base64 -w 0 | tr '+/' '-_' | tr -d '=' >"$session_key_file")
fi
export CHHOTO_SESSION_MASTER_KEY
CHHOTO_SESSION_MASTER_KEY="$(cat "$session_key_file")"

notification_id=chhoto_url_database_damaged
if [ -f /data/urls.sqlite ]; then
	if database_check_output="$(sqlite3 -readonly -cmd '.timeout 5000' /data/urls.sqlite 'PRAGMA integrity_check;' 2>&1)"; then
		database_check_status=0
	else
		database_check_status=$?
	fi

	# Damage: integrity_check ran and found errors, or SQLite reports a corrupt file.
	# Any other error (locked, cannot open) proves nothing; upstream runs its own check next.
	database_damaged=false
	if [ "$database_check_status" -eq 0 ]; then
		[ "$database_check_output" = ok ] || database_damaged=true
	else
		case "$database_check_output" in
		*malformed* | *"not a database"* | *corrupt*) database_damaged=true ;;
		esac
	fi

	if [ "$database_check_status" -eq 0 ] && [ "$database_damaged" = false ]; then
		echo "Database integrity check passed."
	elif [ "$database_damaged" = false ]; then
		echo "Database integrity check inconclusive, starting anyway: $(printf '%s\n' "$database_check_output" | head -n 1)"
		keep_notification=true
	else
		echo "Database integrity check failed; sqlite3 output follows:"
		if [ -n "$database_check_output" ]; then
			printf '%s\n' "$database_check_output" |
				sed -n '1,5{s/^/Database integrity check: /;p;}'
		else
			echo "Database integrity check: (no output)"
		fi
		echo "Creating Home Assistant notification for damaged database."
		notification_message='The app found errors in its link database and stopped so it does not overwrite good data.

1. Go to [Settings > System > Backups](/config/backup) and pick the most recent backup from before the problem started.
2. Restore only the Chhoto URL app from it, not the whole system.
3. Start the app. This message disappears once the database passes the check.

Links created after that backup are lost.'
		notification_body="$(jq -n \
			--arg title "Chhoto URL: Database damaged" \
			--arg message "$notification_message" \
			--arg notification_id "$notification_id" \
			'{title: $title, message: $message, notification_id: $notification_id}')"
		supervisor_post /core/api/services/persistent_notification/create "$notification_body" ||
			echo "Could not create the Home Assistant notification."
		exit 1
	fi
else
	echo "Database integrity check skipped: /data/urls.sqlite does not exist."
fi

# Clear a notification from an earlier failed start, but not on an inconclusive check.
if [ "${keep_notification:-false}" = false ]; then
	dismiss_body="$(jq -n --arg notification_id "$notification_id" \
		'{notification_id: $notification_id}')"
	supervisor_post /core/api/services/persistent_notification/dismiss "$dismiss_body" || true
fi

cd /app
exec /app/chhoto-url
