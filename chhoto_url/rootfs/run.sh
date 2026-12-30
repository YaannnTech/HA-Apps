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

database=/data/urls.sqlite
recovery_dir=/data/recovery-tmp
recovered_database="$recovery_dir/recovered.sqlite"
notification_id=chhoto_url_database_damaged

notify() {
	notification_body="$(jq -n --arg notification_id "$1" --arg title "$2" --arg message "$3" \
		'{title: $title, message: $message, notification_id: $notification_id}')"
	supervisor_post /core/api/services/persistent_notification/create "$notification_body" ||
		echo "Could not create the Home Assistant notification."
}

# The Supervisor replaces all options at once, so send the current ones back with only this one changed.
disable_recover_option() {
	new_options="$(supervisor_get /addons/self/info |
		jq -c '.data.options | objects | {options: (. + {recover_database: false})}' 2>/dev/null || true)"
	if [ -n "$new_options" ] && supervisor_post /addons/self/options "$new_options"; then
		echo "Turned off the option Recover database."
	else
		echo "Could not turn off the option Recover database; turn it off on the Configuration tab."
	fi
}

# Checks a work copy and sets link_count. Needs at least one link: On the first start, upstream backs up
# a database without any table, and that copy passes integrity_check too.
usable_copy() {
	[ "$(sqlite3 "$1" 'PRAGMA integrity_check;' 2>/dev/null)" = ok ] || return 1
	link_count="$(sqlite3 "$1" 'SELECT count(*) FROM urls;' 2>/dev/null)" || return 1
	[ "$link_count" -gt 0 ] || return 1
	# Leave WAL mode, so the copy is one complete file; upstream sets the mode again at start.
	sqlite3 "$1" 'PRAGMA journal_mode=DELETE;' >/dev/null 2>&1
}

# Puts a checked database at $recovered_database and describes it in $recovery_source.
# Works only on copies, so the damaged database stays as it is if nothing usable is found.
find_recovered_database() {
	rm -rf "$recovery_dir"
	mkdir -p "$recovery_dir" || return 1

	# Newest first, by the time in the name: urls.sqlite.<init|daily>.<time>Z
	for backup_name in $(find /data/backups -maxdepth 1 -type f -name 'urls.sqlite.*Z' 2>/dev/null |
		sed 's#.*/##' | sort -t . -k 4 -r); do
		rm -f "$recovered_database"*
		if cp "/data/backups/$backup_name" "$recovered_database" && usable_copy "$recovered_database"; then
			recovery_source="the app's own backup from $(echo "${backup_name##*.}" |
				sed -E 's/^(.{10})T(..)-(..)-..Z$/\1 \2:\3 UTC/')"
			recovery_loss="Links created or changed after that time are lost."
			return 0
		fi
		echo "Skipping backup $backup_name: Damaged or without links."
	done

	echo "No usable backup in the app's storage, reading the links from the damaged database."
	rm -f "$recovered_database"*
	cp "$database" "$recovery_dir/damaged.sqlite" || return 1
	if [ -f "$database-wal" ]; then
		cp "$database-wal" "$recovery_dir/damaged.sqlite-wal" || return 1
	fi
	sqlite3 "$recovery_dir/damaged.sqlite" .recover 2>/dev/null |
		sqlite3 "$recovered_database" >/dev/null 2>&1 || true
	# The search index may be damaged too, or still list lost links; it can be rebuilt from the links.
	sqlite3 "$recovered_database" "INSERT INTO urls_fts(urls_fts) VALUES('rebuild');" >/dev/null 2>&1 || true
	usable_copy "$recovered_database" || return 1
	recovery_source="the readable parts of the damaged database"
	recovery_loss="Some links may be missing or outdated."
}

# Keeps the damaged database under a new name. The last step replaces it in one go: If the app is
# stopped before that, the damaged database is still in place and the next start finds it again.
install_recovered_database() {
	damaged_copy="$database.damaged-$(date -u +%Y-%m-%dT%H-%M-%SZ)"
	ln "$database" "$damaged_copy" || return 1
	# These belong to the damaged database; SQLite could apply an old -wal file to the new one.
	if [ -f "$database-wal" ]; then
		mv "$database-wal" "$damaged_copy-wal" || return 1
	fi
	rm -f "$database-shm"
	sync
	mv -f "$recovered_database" "$database" || return 1
	sync
}

recover_database="$(get_bool_option recover_database false)"
if [ -f "$database" ]; then
	if database_check_output="$(sqlite3 -readonly -cmd '.timeout 5000' "$database" 'PRAGMA integrity_check;' 2>&1)"; then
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
		[ "$recover_database" = False ] || disable_recover_option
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

		if [ "$recover_database" = True ]; then
			echo "Recover database is on, looking for a usable copy."
			if find_recovered_database && install_recovered_database; then
				rm -rf "$recovery_dir"
				echo "Database recovered from $recovery_source, links: $link_count."
				echo "The damaged database was kept as $damaged_copy."
				disable_recover_option
				notify chhoto_url_database_recovered "Chhoto URL: Database recovered" \
					"The app restored $link_count link(s) from $recovery_source. $recovery_loss"
			else
				rm -rf "$recovery_dir"
				echo "Database recovery failed."
				disable_recover_option
				notify "$notification_id" "Chhoto URL: Database recovery failed" \
					'The app could not recover its link database and stopped. The damaged database was not deleted.

If you have a Home Assistant backup from before the problem started:

1. Go to [Settings > System > Backups](/config/backup).
2. Restore only the Chhoto URL app from that backup, not the whole system.
3. Start the app.'
				exit 1
			fi
		else
			echo "Creating Home Assistant notification for damaged database."
			notify "$notification_id" "Chhoto URL: Database damaged" \
				'The app found errors in its link database and stopped so it does not overwrite good data.

**If you have a Home Assistant backup from before the problem started:**

1. Go to [Settings > System > Backups](/config/backup) and pick the most recent one from before that time.
2. Restore only the Chhoto URL app from it, not the whole system.
3. Start the app. This message disappears once the database passes the check.

Links created after that backup are lost.

**If you do not have such a backup:**

1. Open the Configuration tab of the Chhoto URL app, turn on **Recover database** and save.
2. Start the app. It restores its newest usable copy, or else the links it can still read.

Some links may be lost.'
			exit 1
		fi
	fi
else
	echo "Database integrity check skipped: $database does not exist."
fi

# Clear a notification from an earlier failed start, but not on an inconclusive check.
if [ "${keep_notification:-false}" = false ]; then
	dismiss_body="$(jq -n --arg notification_id "$notification_id" \
		'{notification_id: $notification_id}')"
	supervisor_post /core/api/services/persistent_notification/dismiss "$dismiss_body" || true
fi

cd /app
exec /app/chhoto-url
