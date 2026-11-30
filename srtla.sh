#!/bin/bash
# SRTLA bonding sender. Restarts when the set of usable interfaces changes.

HOME_DIR="${STREAMPI_HOME:-$(dirname "$(readlink -f "$0")")}"
CONFIG="$HOME_DIR/stream.conf"
SRTLA_BIN="/usr/local/bin/srtla_send"
LISTEN_PORT="5001"
IPS_FILE="/tmp/srtla_ips"
SRTLA_PID=""

load_kv() {
    local file="$1" line key val k
    shift
    while IFS= read -r line || [ -n "$line" ]; do
        [[ "$line" == *=* ]] || continue
        key="${line%%=*}"
        val="${line#*=}"
        val="${val%\"}"; val="${val#\"}"
        for k in "$@"; do
            [ "$key" = "$k" ] && printf -v "$k" '%s' "$val"
        done
    done < "$file"
}
fail_wait() { echo "$1"; sleep 30; exit 1; }

sleep 3
[ -f "$CONFIG" ] || fail_wait "No config found, waiting..."
SRTLA_SERVER=""; SRTLA_PORT="5000"
load_kv "$CONFIG" SRTLA_SERVER SRTLA_PORT
[ -n "$SRTLA_SERVER" ] || fail_wait "Not configured yet (no SRTLA server), waiting..."
[[ "$SRTLA_SERVER" =~ ^[A-Za-z0-9]([A-Za-z0-9.-]*[A-Za-z0-9])?$ ]] || fail_wait "Invalid SRTLA server"
[[ "$SRTLA_PORT" =~ ^[0-9]{1,5}$ ]] || fail_wait "Invalid SRTLA port"

iface_ip() { ip -4 -o addr show dev "$1" 2>/dev/null | awk '{print $4}' | cut -d/ -f1 | head -1; }
get_ips() { echo "$(iface_ip wlan0) $(iface_ip eth1)"; }

start_srtla() {
    local wifi usb
    wifi=$(iface_ip wlan0); usb=$(iface_ip eth1)
    : > "$IPS_FILE"
    [ -n "$wifi" ] && echo "$wifi" >> "$IPS_FILE"
    [ -n "$usb" ] && echo "$usb" >> "$IPS_FILE"
    if [ ! -s "$IPS_FILE" ]; then
        echo "No network interfaces available, waiting..."
        SRTLA_PID=""
        return
    fi
    "$SRTLA_BIN" "$LISTEN_PORT" "$SRTLA_SERVER" "$SRTLA_PORT" "$IPS_FILE" &
    SRTLA_PID=$!
    echo "Started srtla_send PID=$SRTLA_PID with IPs: $(tr '\n' ' ' < "$IPS_FILE")"
}

kill_srtla() {
    if [ -n "$SRTLA_PID" ]; then
        kill "$SRTLA_PID" 2>/dev/null
        wait "$SRTLA_PID" 2>/dev/null
        SRTLA_PID=""
    fi
}
trap 'kill_srtla; exit 0' TERM INT

LAST_IPS=$(get_ips)
start_srtla

while true; do
    sleep 3
    CURRENT_IPS=$(get_ips)

    if [ "$CURRENT_IPS" != "$LAST_IPS" ]; then
        echo "Network change detected, waiting 10s to stabilize..."
        sleep 10
        CURRENT_IPS=$(get_ips)
        if [ "$CURRENT_IPS" != "$LAST_IPS" ]; then
            echo "Network change confirmed, restarting srtla..."
            kill_srtla
            sleep 1
            start_srtla
        else
            echo "Network stabilized, no restart needed"
        fi
        LAST_IPS=$CURRENT_IPS
    fi

    # Restart if it died, or if we were waiting for an interface that has now appeared
    if [ -n "$SRTLA_PID" ] && ! kill -0 "$SRTLA_PID" 2>/dev/null; then
        echo "srtla_send died, restarting..."
        SRTLA_PID=""
    fi
    if [ -z "$SRTLA_PID" ] && [ -n "$(iface_ip wlan0)$(iface_ip eth1)" ]; then
        start_srtla
    fi
done
