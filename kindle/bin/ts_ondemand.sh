#!/bin/sh
# On-demand Tailscale helper for Kindle Paperwhite 6 (zero idle battery drain).
# Prefers native /dev/net/tun; falls back automatically to userspace-networking + local HTTP proxy.
# Commands: up | down | status | login | auth <tskey-auth-...>
TS_DIR="/var/local/tailscale"
TS_BIN="${TS_DIR}/tailscale"
TSD_BIN="${TS_DIR}/tailscaled"
TS_STATE="${TS_DIR}/tailscaled.state"
TS_SOCK="/tmp/tailscaled.sock"
TS_PID="/tmp/tailscaled.pid"
TS_MODE_FILE="/tmp/tailscaled.mode"
TS_PROXY="127.0.0.1:1055"

is_running() {
    [ -f "$TS_PID" ] && kill -0 "$(cat "$TS_PID" 2>/dev/null)" 2>/dev/null
}

start_daemon() {
    is_running && return 0
    rm -f "$TS_SOCK"
    if [ -c /dev/net/tun ]; then
        "$TSD_BIN" --state="$TS_STATE" --socket="$TS_SOCK" --tun=tailscale0 --no-logs-no-support >/tmp/tailscaled.log 2>&1 &
        echo $! > "$TS_PID"
        echo "tun" > "$TS_MODE_FILE"
        sleep 2
        if ! is_running; then
            rm -f "$TS_SOCK"
            "$TSD_BIN" --state="$TS_STATE" --socket="$TS_SOCK" --tun=userspace-networking --outbound-http-proxy-listen="$TS_PROXY" --no-logs-no-support >/tmp/tailscaled.log 2>&1 &
            echo $! > "$TS_PID"
            echo "proxy" > "$TS_MODE_FILE"
            sleep 2
        fi
    else
        "$TSD_BIN" --state="$TS_STATE" --socket="$TS_SOCK" --tun=userspace-networking --outbound-http-proxy-listen="$TS_PROXY" --no-logs-no-support >/tmp/tailscaled.log 2>&1 &
        echo $! > "$TS_PID"
        echo "proxy" > "$TS_MODE_FILE"
        sleep 2
    fi
    i=0
    while [ ! -S "$TS_SOCK" ] && [ $i -lt 12 ]; do
        usleep 500000 2>/dev/null || sleep 1
        i=$((i + 1))
    done
    is_running
}

stop_daemon() {
    if is_running; then
        PID="$(cat "$TS_PID" 2>/dev/null)"
        kill -TERM "$PID" 2>/dev/null || true
        sleep 1
        kill -0 "$PID" 2>/dev/null && kill -KILL "$PID" 2>/dev/null || true
    fi
    rm -f "$TS_PID" "$TS_SOCK" "$TS_MODE_FILE"
}

case "${1:-status}" in
    up)
        [ -s "$TS_STATE" ] || { echo "UNAUTHENTICATED"; exit 2; }
        start_daemon || { echo "DAEMON_FAIL"; exit 1; }
        "$TS_BIN" --socket="$TS_SOCK" up --accept-dns=false --hostname=kindle-pw6 >/dev/null 2>&1 || true
        i=0
        while [ $i -lt 16 ]; do
            ST="$("$TS_BIN" --socket="$TS_SOCK" status --json 2>/dev/null | sed -n 's/.*"BackendState":"\([^"]*\)".*/\1/p')"
            if [ "$ST" = "Running" ]; then
                MODE="$(cat "$TS_MODE_FILE" 2>/dev/null || echo tun)"
                echo "READY:${MODE}"
                exit 0
            fi
            usleep 500000 2>/dev/null || sleep 1
            i=$((i + 1))
        done
        echo "TIMEOUT"
        stop_daemon
        exit 1
        ;;
    down)
        stop_daemon
        echo "DOWN"
        ;;
    auth)
        KEY="$2"
        [ -n "$KEY" ] || { echo "Usage: ts_ondemand.sh auth <tskey-auth-...>"; exit 1; }
        start_daemon || exit 1
        "$TS_BIN" --socket="$TS_SOCK" up --authkey="$KEY" --accept-dns=false --hostname=kindle-pw6
        ;;
    login)
        start_daemon || exit 1
        "$TS_BIN" --socket="$TS_SOCK" up --accept-dns=false --hostname=kindle-pw6
        ;;
    status)
        if is_running; then
            "$TS_BIN" --socket="$TS_SOCK" status 2>/dev/null || echo "RUNNING"
        elif [ -s "$TS_STATE" ]; then
            echo "IDLE_AUTHENTICATED"
        else
            echo "IDLE_UNAUTHENTICATED"
        fi
        ;;
esac
