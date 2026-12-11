#!/bin/sh
# Kindle Paperwhite 6 background Hub sync worker (strictly forked subprocess, never blocks UI).
# Modes: all (default) | time | flush | dashboard | knowledge | inbox | backup | glow <preset> | annas_search <q> | annas_dl <md5> <title> <author> <mirror>

MODE="${1:-all}"
ARG2="${2:-}"
ARG3="${3:-}"
ARG4="${4:-}"
ARG5="${5:-}"

SETTINGS_DIR="/mnt/us/koreader/settings"
AUTH_ENV="${SETTINGS_DIR}/hub_auth.env"
QUEUE="${SETTINGS_DIR}/goodreadssync_queue.jsonl"
DASH_CACHE="${SETTINGS_DIR}/dashboard_cache.json"
STATUS_OUT="/tmp/lan_sync_status.json"
TS_HELPER="/mnt/us/koreader/bin/ts_ondemand.sh"
EXTRACT_LUA="/mnt/us/koreader/bin/extract_knowledge.lua"
BOOKS_DIR="/mnt/us/books"

if [ "${MODE}" = "glow" ]; then
    LOCK_DIR="/tmp/lan_sync_glow.lock"
    LOCK_STALE=12
    GLOW_OUT="${ARG3:-/tmp/glow_result.json}"
else
    LOCK_DIR="/tmp/lan_sync.lock"
    LOCK_STALE=45
fi

# Atomic directory lock so concurrent runs never collide.
# Interactive glow uses its own lock and waits briefly for rapid taps instead of dropping silently.
LOCK_ACQUIRED=0
LOCK_TRIES=0
while [ "${LOCK_ACQUIRED}" -eq 0 ]; do
    if mkdir "${LOCK_DIR}" 2>/dev/null; then
        LOCK_ACQUIRED=1
        break
    fi
    if [ -f "${LOCK_DIR}/ts" ]; then
        OLD_TS="$(cat "${LOCK_DIR}/ts" 2>/dev/null || echo 0)"
        NOW_CHECK="$(date +%s)"
        if [ "$((NOW_CHECK - OLD_TS))" -gt "${LOCK_STALE}" ]; then
            rm -rf "${LOCK_DIR}"
            if mkdir "${LOCK_DIR}" 2>/dev/null; then
                LOCK_ACQUIRED=1
                break
            fi
        fi
    fi
    if [ "${MODE}" = "glow" ] && [ "${LOCK_TRIES}" -lt 15 ]; then
        LOCK_TRIES=$((LOCK_TRIES + 1))
        usleep 200000 2>/dev/null || sleep 1
    else
        if [ "${MODE}" = "glow" ]; then
            printf '{"ok":false,"error":"light command busy"}' > "${GLOW_OUT}.tmp.$$" && mv -f "${GLOW_OUT}.tmp.$$" "${GLOW_OUT}"
        fi
        exit 0
    fi
done
date +%s > "${LOCK_DIR}/ts"

TS_STARTED_BY_US=0
cleanup() {
    if [ "${TS_STARTED_BY_US}" -eq 1 ] && [ -x "${TS_HELPER}" ]; then
        "${TS_HELPER}" down >/dev/null 2>&1 || true
    fi
    rm -rf "${LOCK_DIR}"
}
trap cleanup EXIT INT TERM

# Keep tmp & userstore clean of Amazon telemetry/core leftovers
rm -f /var/tmp/fm-out-* /var/tmp/crash.before /mnt/us/cmd_*.core 2>/dev/null

HUB_URL="http://192.168.1.50:47770"
TS_HUB_URL="http://100.64.0.10:47770"
HUB_TOKEN=""
GR_ENABLED="1"
if [ -f "${AUTH_ENV}" ]; then
    # shellcheck disable=SC1090
    . "${AUTH_ENV}"
fi

CURL_EXTRA=""
HUB_REACHABLE=0
VIA_TAILSCALE=0
TIME_SYNCED=0
DRIFT_S=0
GR_FLUSHED=0
DASH_OK=0
INBOX_PULLED=0
KNOWLEDGE_OK=0
BACKUP_OK=0
GLOW_OK=0

# 1. Reach Hub: LAN first (<1.2s), else On-Demand Tailscale (zero idle battery drain!)
TIME_JSON="$(/usr/bin/curl -fsS --connect-timeout 1.2 --max-time 2.5 "${HUB_URL}/v1/time" 2>/dev/null || true)"
if [ -n "${TIME_JSON}" ]; then
    HUB_REACHABLE=1
elif [ -x "${TS_HELPER}" ] && [ -s /var/local/tailscale/tailscaled.state ]; then
    TS_WAS_UP=0
    if [ -f /tmp/tailscaled.pid ] && kill -0 "$(cat /tmp/tailscaled.pid 2>/dev/null)" 2>/dev/null; then
        TS_WAS_UP=1
    fi
    TS_RES="$("${TS_HELPER}" up 2>/dev/null || true)"
    case "${TS_RES}" in
        READY:proxy)
            [ "${TS_WAS_UP}" -eq 0 ] && TS_STARTED_BY_US=1
            HUB_URL="${TS_HUB_URL}"
            CURL_EXTRA="--proxy http://127.0.0.1:1055"
            TIME_JSON="$(/usr/bin/curl -fsS ${CURL_EXTRA} --connect-timeout 3 --max-time 6 "${HUB_URL}/v1/time" 2>/dev/null || true)"
            [ -n "${TIME_JSON}" ] && { HUB_REACHABLE=1; VIA_TAILSCALE=1; }
            ;;
        READY:tun)
            [ "${TS_WAS_UP}" -eq 0 ] && TS_STARTED_BY_US=1
            HUB_URL="${TS_HUB_URL}"
            TIME_JSON="$(/usr/bin/curl -fsS --connect-timeout 3 --max-time 6 "${HUB_URL}/v1/time" 2>/dev/null || true)"
            [ -n "${TIME_JSON}" ] && { HUB_REACHABLE=1; VIA_TAILSCALE=1; }
            ;;
    esac
fi

# Fast-path interactive mode: glow (never uses nested ${VAR:-{...}} because BusyBox ash closes at first '}')
if [ "${MODE}" = "glow" ]; then
    GLOW_TMP="${GLOW_OUT}.tmp.$$"
    if [ "${HUB_REACHABLE}" -eq 1 ] && [ -n "${HUB_TOKEN}" ]; then
        PRESET="${ARG2:-toggle}"
        RESP="$(/usr/bin/curl -sS ${CURL_EXTRA} --connect-timeout 2 --max-time 5 \
            -H "Authorization: Bearer ${HUB_TOKEN}" \
            -H "Content-Type: application/json" \
            -d "{\"preset\":\"${PRESET}\"}" \
            "${HUB_URL}/v1/glow" 2>/dev/null || true)"
        case "${RESP}" in
            '{'*)
                printf '%s' "${RESP}" > "${GLOW_TMP}"
                ;;
            *)
                printf '{"ok":false,"error":"empty response from hub"}' > "${GLOW_TMP}"
                ;;
        esac
    elif [ "${HUB_REACHABLE}" -eq 1 ]; then
        printf '{"ok":false,"error":"missing hub token"}' > "${GLOW_TMP}"
    else
        printf '{"ok":false,"error":"hub unreachable"}' > "${GLOW_TMP}"
    fi
    mv -f "${GLOW_TMP}" "${GLOW_OUT}"
    if [ "${GLOW_OUT}" != "/tmp/glow_result.json" ]; then
        cp -f "${GLOW_OUT}" /tmp/glow_result.json 2>/dev/null || true
    fi
    exit 0
fi

# 2. Zero-Drift Clock + RTC Sync (or NTP fallback off-LAN without Tailscale)
if [ "${HUB_REACHABLE}" -eq 1 ] && [ -n "${TIME_JSON}" ]; then
    SERVER_EPOCH="$(printf '%s' "${TIME_JSON}" | sed -n 's/.*"epoch":\([0-9][0-9]*\).*/\1/p')"
    if [ -n "${SERVER_EPOCH}" ] && [ "${SERVER_EPOCH}" -gt 1700000000 ]; then
        LOCAL_EPOCH="$(date +%s)"
        DRIFT_S="$((SERVER_EPOCH - LOCAL_EPOCH))"
        ABS_DRIFT="${DRIFT_S#-}"
        if [ "${ABS_DRIFT}" -ge 1 ]; then
            date -u -s "@${SERVER_EPOCH}" >/dev/null 2>&1 || true
            if [ "${ABS_DRIFT}" -ge 2 ] && [ -x /usr/sbin/setdate ]; then
                /usr/sbin/setdate "${SERVER_EPOCH}" >/dev/null 2>&1 || true
            fi
        fi
        LAST_RTC="$(cat /tmp/last_rtc_sync 2>/dev/null || echo 0)"
        if [ "${ABS_DRIFT}" -ge 2 ] || [ "$((SERVER_EPOCH - LAST_RTC))" -ge 3600 ]; then
            /sbin/hwclock -u -w >/dev/null 2>&1 || true
            echo "${SERVER_EPOCH}" > /tmp/last_rtc_sync
        fi
        TIME_SYNCED=1
    fi
else
    NOW_FALLBACK="$(date +%s)"
    LAST_NTP="$(cat /tmp/last_ntp_fallback 2>/dev/null || echo 0)"
    if [ "$((NOW_FALLBACK - LAST_NTP))" -ge 3600 ] && [ -x /usr/bin/ntpdate ]; then
        if /usr/bin/ntpdate -u -t 2 pool.ntp.org >/dev/null 2>&1; then
            /sbin/hwclock -u -w >/dev/null 2>&1 || true
            date +%s > /tmp/last_ntp_fallback
            TIME_SYNCED=1
        fi
    fi
fi

# 3. Goodreads Batch Queue Flush
if [ "${HUB_REACHABLE}" -eq 1 ] && [ "${GR_ENABLED}" = "1" ] && [ -n "${HUB_TOKEN}" ] && [ "${MODE}" != "time" ]; then
    if [ -s "${QUEUE}" ]; then
        SEND_TMP="${QUEUE}.sending"
        cp -f "${QUEUE}" "${SEND_TMP}"
        SENT_LINES="$(wc -l < "${SEND_TMP}" | tr -d ' ')"
        if [ "${SENT_LINES}" -gt 0 ]; then
            RESP="$(/usr/bin/curl -fsS ${CURL_EXTRA} --connect-timeout 2 --max-time 6 \
                -H "Authorization: Bearer ${HUB_TOKEN}" \
                -H "Content-Type: application/x-ndjson" \
                --data-binary @"${SEND_TMP}" \
                "${HUB_URL}/v1/snapshots" 2>/dev/null || true)"
            if printf '%s' "${RESP}" | grep -q '"accepted"'; then
                GR_FLUSHED="${SENT_LINES}"
                CUR_LINES="$(wc -l < "${QUEUE}" 2>/dev/null | tr -d ' ')"
                if [ -z "${CUR_LINES}" ] || [ "${CUR_LINES}" -le "${SENT_LINES}" ]; then
                    rm -f "${QUEUE}"
                else
                    REST_START="$((SENT_LINES + 1))"
                    tail -n "+${REST_START}" "${QUEUE}" > "${QUEUE}.rest" && mv -f "${QUEUE}.rest" "${QUEUE}"
                fi
            fi
        fi
        rm -f "${SEND_TMP}"
    fi
fi

# 4. Async Book / Article / Magazine Inbox Auto-Pull
if [ "${HUB_REACHABLE}" -eq 1 ] && [ -n "${HUB_TOKEN}" ] && [ "${MODE}" = "all" -o "${MODE}" = "inbox" ]; then
    INBOX_JSON="/tmp/hub_inbox.json"
    if /usr/bin/curl -fsS ${CURL_EXTRA} --connect-timeout 2 --max-time 6 \
        -H "Authorization: Bearer ${HUB_TOKEN}" \
        "${HUB_URL}/v1/inbox" -o "${INBOX_JSON}" 2>/dev/null; then
        # Parse items using luajit rapidjson (zero fragile shell JSON parsing!)
        (cd /mnt/us/koreader && LD_LIBRARY_PATH="/mnt/us/koreader/libs:${LD_LIBRARY_PATH}" /mnt/us/koreader/luajit -e '
            package.cpath = "/mnt/us/koreader/common/?.so;/mnt/us/koreader/libs/lib?.so;/mnt/us/koreader/libs/?.so;/mnt/us/koreader/?.so;" .. package.cpath
            local json = require("rapidjson")
            local f = io.open("/tmp/hub_inbox.json", "r")
            if not f then os.exit(0) end
            local ok, d = pcall(json.decode, f:read("*a"))
            f:close()
            if not ok or type(d) ~= "table" or type(d.items) ~= "table" then os.exit(0) end
            for _, it in ipairs(d.items) do
                if it.id and it.filename then
                    local sub = tostring(it.dest_subdir or "Books"):gsub("[^%w%._%-]", "")
                    if sub == "" then sub = "Books" end
                    local fn = tostring(it.filename):gsub("[\r\n/]", "_")
                    io.write(it.id, "\t", sub, "\t", fn, "\n")
                end
            end
        ') > /tmp/hub_inbox.tsv 2>/dev/null || true

        ACK_IDS=""
        if [ -s /tmp/hub_inbox.tsv ]; then
            while IFS="$(printf '\t')" read -r IID SUBDIR FNAME; do
                [ -n "${IID}" ] && [ -n "${FNAME}" ] || continue
                DEST_DIR="${BOOKS_DIR}/${SUBDIR}"
                mkdir -p "${DEST_DIR}"
                DEST_FILE="${DEST_DIR}/${FNAME}"
                PART_FILE="${DEST_FILE}.part"
                if /usr/bin/curl -fsS ${CURL_EXTRA} --connect-timeout 3 --max-time 45 \
                    -H "Authorization: Bearer ${HUB_TOKEN}" \
                    "${HUB_URL}/v1/inbox/file/${IID}" -o "${PART_FILE}" 2>/dev/null; then
                    if [ -s "${PART_FILE}" ]; then
                        mv -f "${PART_FILE}" "${DEST_FILE}"
                        INBOX_PULLED="$((INBOX_PULLED + 1))"
                        if [ -n "${ACK_IDS}" ]; then
                            ACK_IDS="${ACK_IDS},\"${IID}\""
                        else
                            ACK_IDS="\"${IID}\""
                        fi
                    else
                        rm -f "${PART_FILE}"
                    fi
                else
                    rm -f "${PART_FILE}"
                fi
            done < /tmp/hub_inbox.tsv
        fi
        if [ -n "${ACK_IDS}" ]; then
            /usr/bin/curl -fsS ${CURL_EXTRA} --connect-timeout 2 --max-time 5 \
                -H "Authorization: Bearer ${HUB_TOKEN}" \
                -H "Content-Type: application/json" \
                -d "{\"ids\":[${ACK_IDS}]}" \
                "${HUB_URL}/v1/inbox/ack" >/dev/null 2>&1 || true
        fi
        rm -f "${INBOX_JSON}" /tmp/hub_inbox.tsv
    fi
fi

# 5. Highlights -> Markdown + Vocab -> Anki + Reading Stats Sync (throttled to 15m unless explicit)
if [ "${HUB_REACHABLE}" -eq 1 ] && [ -n "${HUB_TOKEN}" ] && [ -f "${EXTRACT_LUA}" ] && [ "${MODE}" = "all" -o "${MODE}" = "knowledge" ]; then
    NOW_K="$(date +%s)"
    LAST_K="$(cat /tmp/last_knowledge_sync 2>/dev/null || echo 0)"
    if [ "${MODE}" = "knowledge" ] || [ "$((NOW_K - LAST_K))" -ge 900 ]; then
        if (cd /mnt/us/koreader && LD_LIBRARY_PATH="/mnt/us/koreader/libs:${LD_LIBRARY_PATH}" /mnt/us/koreader/luajit "${EXTRACT_LUA}" /tmp/knowledge_payload.json) >/dev/null 2>&1; then
            if [ -s /tmp/knowledge_payload.json ]; then
                KRESP="$(/usr/bin/curl -fsS ${CURL_EXTRA} --connect-timeout 2 --max-time 10 \
                    -H "Authorization: Bearer ${HUB_TOKEN}" \
                    -H "Content-Type: application/json" \
                    --data-binary @/tmp/knowledge_payload.json \
                    "${HUB_URL}/v1/highlights/sync" 2>/dev/null || true)"
                if printf '%s' "${KRESP}" | grep -q '"ok":true'; then
                    KNOWLEDGE_OK=1
                    echo "${NOW_K}" > /tmp/last_knowledge_sync
                fi
            fi
        fi
        rm -f /tmp/knowledge_payload.json
    fi
fi

# 6. Incremental Auto-Backup of KOReader DBs, Settings & Highlights (once per 12h or explicit)
if [ "${HUB_REACHABLE}" -eq 1 ] && [ -n "${HUB_TOKEN}" ] && [ "${MODE}" = "all" -o "${MODE}" = "backup" ]; then
    NOW_B="$(date +%s)"
    STAMP_FILE="${SETTINGS_DIR}/.last_hub_backup"
    LAST_B="$(cat "${STAMP_FILE}" 2>/dev/null || echo 0)"
    if [ "${MODE}" = "backup" ] || [ "$((NOW_B - LAST_B))" -ge 43200 ]; then
        BK_TMP="/tmp/koreader_pulse_backup.tar.gz"
        (
            cd /mnt/us/koreader && tar -czf "${BK_TMP}" \
                settings.reader.lua history.lua \
                settings/statistics.sqlite3 settings/vocabulary_builder.sqlite3 \
                settings/gestures.lua settings/profiles.lua settings/opds.lua \
                2>/dev/null || true
        )
        if [ -s "${BK_TMP}" ]; then
            BRESP="$(/usr/bin/curl -fsS ${CURL_EXTRA} --connect-timeout 2 --max-time 15 \
                -H "Authorization: Bearer ${HUB_TOKEN}" \
                -H "Content-Type: application/octet-stream" \
                --data-binary @"${BK_TMP}" \
                "${HUB_URL}/v1/backup/upload?label=pulse" 2>/dev/null || true)"
            if printf '%s' "${BRESP}" | grep -q '"ok":true'; then
                BACKUP_OK=1
                echo "${NOW_B}" > "${STAMP_FILE}"
            fi
        fi
        rm -f "${BK_TMP}"
    fi
fi

# 7. Dashboard Cache Fetch (Weather + Calendar + Goodreads + Inbox + Streak + Daily Flashback)
if [ "${HUB_REACHABLE}" -eq 1 ] && [ -n "${HUB_TOKEN}" ] && [ "${MODE}" != "time" ] && [ "${MODE}" != "flush" ]; then
    DASH_TMP="${DASH_CACHE}.tmp"
    if /usr/bin/curl -fsS ${CURL_EXTRA} --connect-timeout 2 --max-time 6 \
        -H "Authorization: Bearer ${HUB_TOKEN}" \
        "${HUB_URL}/v1/dashboard" -o "${DASH_TMP}" 2>/dev/null; then
        if [ -s "${DASH_TMP}" ] && head -c 1 "${DASH_TMP}" | grep -q '{'; then
            mv -f "${DASH_TMP}" "${DASH_CACHE}"
            DASH_OK=1
        else
            rm -f "${DASH_TMP}"
        fi
    else
        rm -f "${DASH_TMP}"
    fi
fi

GR_LEFT=0
if [ -s "${QUEUE}" ]; then
    GR_LEFT="$(wc -l < "${QUEUE}" 2>/dev/null | tr -d ' ')"
fi

NOW_FINAL="$(date +%s)"
OK_BOOL="false"
if [ "${HUB_REACHABLE}" -eq 1 ] || [ "${TIME_SYNCED}" -eq 1 ]; then
    OK_BOOL="true"
fi

cat > "${STATUS_OUT}.tmp" <<EOF
{"ok":${OK_BOOL},"ts":${NOW_FINAL},"hub":${HUB_REACHABLE},"via_ts":${VIA_TAILSCALE},"time_synced":${TIME_SYNCED},"drift_s":${DRIFT_S},"gr_flushed":${GR_FLUSHED},"gr_left":${GR_LEFT},"dash_ok":${DASH_OK},"inbox_pulled":${INBOX_PULLED},"knowledge_ok":${KNOWLEDGE_OK},"backup_ok":${BACKUP_OK}}
EOF
mv -f "${STATUS_OUT}.tmp" "${STATUS_OUT}"
