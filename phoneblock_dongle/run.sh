#!/usr/bin/with-contenv bashio
set -e

DATA_DIR=/data
CONFIG_FILE=${DATA_DIR}/dongle.conf
mkdir -p "${DATA_DIR}"

if [ -f "${CONFIG_FILE}" ]; then
    bashio::log.info "Using persistent configuration from ${CONFIG_FILE}"
else
    bashio::log.info "No configuration yet; configure the dongle in the web UI"
fi

# Optional: Without it the account is linked in the web UI, and the service
# keeps the linked token in dongle.conf.
phoneblock_token=""
bashio::config.has_value 'phoneblock_token' && phoneblock_token="$(bashio::config 'phoneblock_token')"
contact_host=""
contact_port=""
bashio::config.has_value 'contact_host' && contact_host="$(bashio::config 'contact_host')"
bashio::config.has_value 'contact_port' && contact_port="$(bashio::config 'contact_port')"
if [ -n "${contact_host}" ] && ! [[ "${contact_host}" =~ ^[A-Za-z0-9._:-]{1,63}$ ]]; then
    bashio::log.error "Advertised host must be a hostname or IP address of at most 63 characters"
    exit 1
fi

# Seed the dongle's timezone from Home Assistant's the first time. HA passes
# TZ as a zone name (e.g. Europe/Berlin); the service expects the POSIX rule,
# which is the last line of the zone file. A timezone chosen later in the web
# UI is kept, since this only fills in a missing entry.
host_tz=""
if [ -n "${TZ:-}" ] && [ -f "/usr/share/zoneinfo/${TZ}" ]; then
    host_tz="$(tail -n 1 "/usr/share/zoneinfo/${TZ}")"
    [[ "${host_tz}" =~ ^[[:print:]]{2,63}$ ]] || host_tz=""
fi

config_source="${CONFIG_FILE}"
[ -f "${config_source}" ] || config_source=/dev/null
# Older app versions wrote their settings without a section header. The
# service only reads the [phoneblock] section and keeps every other line as
# it is, so once that section exists, the lines before the first header are
# unused leftovers (including an old token and Fritz!Box password): Drop them.
section_re='^[[:space:]]*\[phoneblock\][[:space:]]*$'
drop_legacy=""
legacy_lines=0
if grep -q "${section_re}" "${config_source}"; then
    drop_legacy=1
    legacy_lines="$(awk '/^[[:space:]]*\[/ { exit } NF { n++ } END { print n + 0 }' "${config_source}")"
fi
# Empty values remove the key, so clearing an option restores auto-detection.
# The token is the exception: An empty option keeps the stored, linked token.
( umask 077; PB_TOKEN="${phoneblock_token}" PB_CONTACT_HOST="${contact_host}" \
PB_CONTACT_PORT="${contact_port}" PB_HOST_TZ="${host_tz}" PB_DROP_LEGACY="${drop_legacy}" awk '
    BEGIN {
        n = split("pb_token contact_host contact_port", keys, " ")
        vals["pb_token"] = ENVIRON["PB_TOKEN"]
        vals["contact_host"] = ENVIRON["PB_CONTACT_HOST"]
        vals["contact_port"] = ENVIRON["PB_CONTACT_PORT"]
        host_tz = ENVIRON["PB_HOST_TZ"]
        drop_legacy = ENVIRON["PB_DROP_LEGACY"]
    }
    function emit(  i) {
        if (done) return
        for (i = 1; i <= n; i++) if (vals[keys[i]] != "") print keys[i] "=" vals[keys[i]]
        if (host_tz != "" && !have_tz) print "timezone=" host_tz
        done = 1
    }
    /^[[:space:]]*\[/ {
        if (in_section) emit()
        in_section = ($0 ~ /^[[:space:]]*\[phoneblock\][[:space:]]*$/)
        seen = seen || in_section
        any_header = 1
    }
    !any_header && drop_legacy != "" { next }
    in_section && /^(contact_host|contact_port)=/ { next }
    in_section && /^pb_token=/ && vals["pb_token"] != "" { next }
    in_section && /^timezone=/ { have_tz = 1 }
    { print }
    END {
        if (in_section) emit()
        else if (!seen) { print "[phoneblock]"; emit() }
    }
' "${config_source}" > "${CONFIG_FILE}.new" )
mv "${CONFIG_FILE}.new" "${CONFIG_FILE}"
bashio::log.info "Applied the app configuration"
if [ "${legacy_lines}" -gt 0 ]; then
    bashio::log.info "Removed ${legacy_lines} unused settings lines of an older app version from ${CONFIG_FILE}"
fi

# Read a key the way the service does: Only from the [phoneblock] section.
config_value() {
    # Via ENVIRON, since awk -v would turn the regex's \[ into [.
    PB_SECTION_RE="${section_re}" awk -v key="$1" '
        /^[[:space:]]*\[/ { in_section = ($0 ~ ENVIRON["PB_SECTION_RE"]); next }
        in_section && index($0, key "=") == 1 { value = substr($0, length(key) + 2) }
        END { print value }
    ' "${CONFIG_FILE}"
}
sip_host="$(config_value sip_host)"
sip_port="$(config_value sip_port)"
sip_user="$(config_value sip_user)"

bashio::log.info "Starting PhoneBlock Dongle SIP service"
bashio::log.info "SIP config: host=${sip_host} port=${sip_port} user=${sip_user}"

if ! addon_info="$(curl -fsS \
    -H "Authorization: Bearer ${SUPERVISOR_TOKEN}" \
    http://supervisor/addons/self/info)"; then
    bashio::log.error "Could not retrieve app information from the Supervisor"
    exit 1
fi
if ! ingress_port="$(jq -er '.data.ingress_port' <<< "${addon_info}")"; then
    bashio::log.error "Could not retrieve the assigned Home Assistant ingress port"
    exit 1
fi
if ! [[ "${ingress_port}" =~ ^[1-9][0-9]{0,4}$ ]] || (( ingress_port > 65535 )); then
    bashio::log.error "Supervisor returned an invalid ingress port: ${ingress_port}"
    exit 1
fi
# The Supervisor prefixes the slug with a repository hash for custom repositories.
addon_slug="$(jq -r '.data.slug // "phoneblock_dongle"' <<< "${addon_info}")"
config_link="/config/app/${addon_slug}/config"

# Needs homeassistant_api: true in config.yaml. Returns curl's status;
# notify_ha ignores it, so a Core outage does not stop the app.
send_ha_notification() {
    local service="$1" notification_id="$2" title="${3:-}" message="${4:-}" payload
    if [ "${service}" = "create" ]; then
        payload="$(jq -n --arg id "${notification_id}" --arg title "${title}" --arg message "${message}" \
            '{notification_id: $id, title: $title, message: $message}')"
    else
        payload="$(jq -n --arg id "${notification_id}" '{notification_id: $id}')"
    fi
    curl -sf --max-time 10 -X POST \
        -H "Authorization: Bearer ${SUPERVISOR_TOKEN}" \
        -H "Content-Type: application/json" \
        -d "${payload}" \
        "http://supervisor/core/api/services/persistent_notification/${service}" >/dev/null 2>&1
}
notify_ha() {
    send_ha_notification "$@" || true
}

TOKEN_NOTIFICATION_ID="phoneblock_dongle_token_invalid"
notify_token_rejected() {
    local message
    message="PhoneBlock rejected the API token. If the **PhoneBlock token** field on the app's "
    message+="**Configuration** tab ([Open configuration](${config_link})) is filled, enter a valid token or clear the field, save, and restart the app. "
    message+="If the field is empty, or after you cleared it, open the app's web UI and click **Renew** next to the PhoneBlock token on the **Status** page to link your account again."
    notify_ha create "${TOKEN_NOTIFICATION_ID}" "PhoneBlock: Token rejected" \
        "${message}"
}

# Only a definite 401/403 blocks the start; an outage must not keep a good setup offline.
# Without a token option the web UI must stay reachable to link the account.
if [ -n "${phoneblock_token}" ]; then
    pb_url="$(sed -n 's/^pb_url=//p' "${CONFIG_FILE}")"
    pb_url="${pb_url:-https://phoneblock.net/phoneblock}"
    token_status="$(printf 'Authorization: Bearer %s\n' "${phoneblock_token}" \
        | curl -sS -o /dev/null -w '%{http_code}' --max-time 20 -H @- "${pb_url}/api/test" 2>/dev/null || true)"
    case "${token_status}" in
        401|403)
            bashio::log.error "PhoneBlock rejected the token (HTTP ${token_status}); not starting"
            notify_token_rejected
            exit 1
            ;;
        200) notify_ha dismiss "${TOKEN_NOTIFICATION_ID}" ;;
        *) bashio::log.warning "Could not verify the PhoneBlock token (HTTP ${token_status:-none}); starting anyway" ;;
    esac
else
    notify_ha dismiss "${TOKEN_NOTIFICATION_ID}"
fi

# Point to the companion integration once. The flag is only written after Home
# Assistant answered (integration found or hint sent), so a start while Core
# is down tries again next time.
INTEGRATION_HINT_FLAG=/data/.integration_hint_shown
if [ ! -e "${INTEGRATION_HINT_FLAG}" ] \
    && ha_components="$(curl -sf --max-time 10 -H "Authorization: Bearer ${SUPERVISOR_TOKEN}" \
        http://supervisor/core/api/config | jq -ec '.components')"; then
    hint_link="https://my.home-assistant.io/redirect/hacs_repository/?owner=YaannnTech&repository=HA-PhoneBlock-Integration&category=integration"
    hint_message="A [companion integration with dashboard card](${hint_link}) is available for the PhoneBlock app."
    hint_message+=" It keeps all-time call statistics and offers a dashboard card with the recent calls and Spam and Whitelist buttons."
    hint_message+=" Install it from the Marketplace (HACS). This hint is only shown once."
    if jq -e 'index("phoneblock")' <<< "${ha_components}" >/dev/null \
        || send_ha_notification create "phoneblock_dongle_integration_hint" \
            "PhoneBlock: Companion integration available" "${hint_message}"; then
        touch "${INTEGRATION_HINT_FLAG}"
    fi
fi

WEB_PORT_FILE=/run/phoneblock-web-port
rm -f "${WEB_PORT_FILE}" "${WEB_PORT_FILE}.tmp"

# The service logs unconditionally; drop full SIP message dumps, keepalives and
# routine registration handshake lines, keeping summaries, warnings and errors.
# mawk (Debian's awk) holds back piped input without -W interactive, so a
# warning would only reach the log with the next line.
quiet_log() {
    mawk -W interactive '
        /^[IWE] \([0-9]+\) / {
            dump = ($0 ~ /^I \([0-9]+\) sip: (→|←) .*[0-9]+ bytes\)?:$/)
            if (dump || $0 ~ /^I \([0-9]+\) sip: (→ SIP keepalive ping|challenge: realm=|re-REGISTERED \(|← [0-9]+ \()/) next
        }
        dump { next }
        { print; fflush() }
    '
}

# The platform comment in the service's User-Agent, so PhoneBlock's API key
# list tells this app from a Raspberry Pi install ("Linux").
export PHONEBLOCK_PLATFORM="Linux; HA"

# Since 2.0.3 the service logs only warnings and errors by default. Keep the
# INFO lines (calls, webhook, blocklist sync, registration) in the app log.
export PHONEBLOCK_LOG_LEVEL=info

dongle_args=(--web 0 --web-bind 127.0.0.1
    --web-port-file "${WEB_PORT_FILE}" --config "${CONFIG_FILE}")
if bashio::config.true 'verbose_log'; then
    /usr/bin/phoneblock-dongle "${dongle_args[@]}" &
else
    /usr/bin/phoneblock-dongle "${dongle_args[@]}" 2> >(quiet_log >&2) &
fi
dongle_pid=$!

cleanup() {
    kill -TERM "${dongle_pid}" 2>/dev/null || true
    wait "${dongle_pid}" 2>/dev/null || true
    nginx -s quit >/dev/null 2>&1 || true
}
trap cleanup EXIT
trap 'exit 0' INT TERM

attempt=0
while [ ! -s "${WEB_PORT_FILE}" ] && [ "${attempt}" -lt 100 ]; do
    if ! kill -0 "${dongle_pid}" 2>/dev/null; then
        wait "${dongle_pid}" || true
        bashio::log.error "PhoneBlock service exited before binding its web port"
        exit 1
    fi
    sleep 0.1
    attempt=$((attempt + 1))
done
if [ ! -s "${WEB_PORT_FILE}" ]; then
    bashio::log.error "Timed out waiting for PhoneBlock's web port"
    exit 1
fi

web_port="$(cat "${WEB_PORT_FILE}")"
if ! [[ "${web_port}" =~ ^[1-9][0-9]{0,4}$ ]] || (( web_port > 65535 )); then
    bashio::log.error "PhoneBlock published an invalid web port: ${web_port}"
    exit 1
fi

sed -e "s/@INGRESS_PORT@/${ingress_port}/g" \
    -e "s/@WEB_PORT@/${web_port}/g" \
    /etc/nginx/phoneblock.conf.template \
    > /etc/nginx/conf.d/phoneblock.conf
nginx
bashio::log.info "Local API for Home Assistant (GET /api/calls, /api/status, /api/phonebooks; POST /api/rate, /api/whitelist, /api/phonebook/add): http://127.0.0.1:${ingress_port}"
bashio::log.info "PhoneBlock web server bound to dynamic loopback port ${web_port}"

# The service re-tests the token daily; surface a rejection without log digging.
token_notified=0
while kill -0 "${dongle_pid}" 2>/dev/null; do
    token_ok="$(curl -sf --max-time 5 "http://127.0.0.1:${web_port}/api/status" \
        | jq -r '.phoneblock.token_ok' 2>/dev/null || true)"
    if [ "${token_ok}" = "false" ] && [ "${token_notified}" -eq 0 ]; then
        bashio::log.error "PhoneBlock rejected the token; notifying Home Assistant"
        notify_token_rejected
        token_notified=1
    elif [ "${token_ok}" = "true" ] && [ "${token_notified}" -eq 1 ]; then
        notify_ha dismiss "${TOKEN_NOTIFICATION_ID}"
        token_notified=0
    fi
    sleep 60 &
    wait $! || true
done

wait "${dongle_pid}"
