#!/bin/bash
# Watches the stream and reports up / down / stuck.
#
# "Up" means the STREAM'S OWN upload is flowing: UDP that the stream user sends out of the Pi over WiFi or the
# tether (loopback excluded), counted by an iptables owner-match rule. It does NOT mean "the Pi sent some bytes":
# Tailscale, SSH, the web app and SRTLA handshake retries used to look like a live stream.
# If the kernel has no owner-match support we fall back to total WiFi+tether traffic (less accurate) and say so.

STREAM_SERVICE="stream.service"
SRTLA_SERVICE="srtla.service"
STATUS_FILE="/tmp/stream_status"
SAMPLE_SECONDS="${SAMPLE_SECONDS:-2}"
LOOP_SECONDS="${LOOP_SECONDS:-15}"
NET_SYS="${NET_SYS:-/sys/class/net}"
MIN_BYTES=10000          # per sample (~40 kbps); handshake retries and keepalives stay far below this
COUNTER_COMMENT="streampi-tx"
USE_FALLBACK=""
WARNED_FALLBACK=""

send_discord() {
    # Discord notifications disabled - bot not included in this version
    echo "[notify] $1"
}

# The real stream pipeline only (the thumbnail grabber also runs gst-launch, so don't match on that)
pipeline_pid() { pgrep -f "srt://127.0.0.1:5001" | head -1; }

stream_uid() {
    local user
    user=$(systemctl show -p User --value "$SRTLA_SERVICE" 2>/dev/null)
    [ -n "$user" ] || user=root
    id -u "$user" 2>/dev/null || echo 0
}

# Pure counting rule (no target): UDP leaving the Pi that was sent by the stream user
ensure_counter() {
    local uid="$1"
    local rule=(-p udp -m owner --uid-owner "$uid" ! -o lo -m comment --comment "$COUNTER_COMMENT")
    iptables -t mangle -C POSTROUTING "${rule[@]}" 2>/dev/null && return 0
    iptables -t mangle -A POSTROUTING "${rule[@]}" 2>/dev/null
}
read_counter() {
    iptables -t mangle -nvxL POSTROUTING 2>/dev/null | grep -F "$COUNTER_COMMENT" | awk '{s += $2} END {print s + 0}'
}
iface_total() {
    echo $(( $(cat "$NET_SYS/wlan0/statistics/tx_bytes" 2>/dev/null || echo 0) + \
             $(cat "$NET_SYS/eth1/statistics/tx_bytes" 2>/dev/null || echo 0) ))
}

# Bytes the stream sent during one sample
sample_bytes() {
    local a b d
    if [ -z "$USE_FALLBACK" ]; then
        a=$(read_counter); sleep "$SAMPLE_SECONDS"; b=$(read_counter)
    else
        a=$(iface_total);  sleep "$SAMPLE_SECONDS"; b=$(iface_total)
    fi
    d=$(( b - a ))
    [ "$d" -lt 0 ] && d=0        # counter was reset (rules flushed): ignore this sample
    echo "$d"
}

mark_down() {
    if [ "$LAST_STATUS" != "down" ]; then
        rm -f /tmp/stream_connected /tmp/stuck_count
        send_discord "🔴 Stream is DOWN — $1"
        echo "down" > "$STATUS_FILE"
        LAST_STATUS="down"
    fi
}

evaluate() {
    local uid bytes kbps stuck
    NEXT_SLEEP="$LOOP_SECONDS"

    if [ "$(systemctl is-active "$STREAM_SERVICE")" != "active" ]; then
        mark_down "service not running"; NEXT_SLEEP=10; return
    fi
    if [ -z "$(pipeline_pid)" ]; then
        mark_down "pipeline not running"; NEXT_SLEEP=10; return
    fi

    uid=$(stream_uid)
    if ensure_counter "$uid"; then
        USE_FALLBACK=""
    else
        USE_FALLBACK=1
        if [ -z "$WARNED_FALLBACK" ]; then
            echo "iptables owner match unavailable - using total WiFi+tether traffic (less accurate)"
            WARNED_FALLBACK=1
        fi
    fi

    bytes=$(sample_bytes)
    kbps=$(( bytes * 8 / SAMPLE_SECONDS / 1000 ))

    if [ "$bytes" -lt "$MIN_BYTES" ]; then
        stuck=$(( $(cat /tmp/stuck_count 2>/dev/null || echo 0) + 1 ))
        echo "$stuck" > /tmp/stuck_count
        if [ "$stuck" -ge 4 ] && [ "$LAST_STATUS" != "stuck" ]; then
            rm -f /tmp/stream_connected /tmp/stuck_count
            send_discord "⚠️ Stream may be stuck — no data sending (${kbps} kbps)"
            echo "stuck" > "$STATUS_FILE"
            LAST_STATUS="stuck"
            systemctl restart "$STREAM_SERVICE"      # one restart per stuck episode
        fi
    else
        echo 0 > /tmp/stuck_count
        if [ "$LAST_STATUS" != "up" ]; then
            date +%s > /tmp/stream_connected
            send_discord "🟢 Stream is UP — streaming at ~${kbps} kbps"
            echo "up" > "$STATUS_FILE"
            LAST_STATUS="up"
        fi
    fi
}

[ -f "$STATUS_FILE" ] || echo "unknown" > "$STATUS_FILE"
LAST_STATUS=$(cat "$STATUS_FILE")

while true; do
    evaluate
    if [ -n "${MONITOR_LOOPS:-}" ]; then          # used by tests
        MONITOR_LOOPS=$(( MONITOR_LOOPS - 1 ))
        [ "$MONITOR_LOOPS" -le 0 ] && break
    fi
    sleep "$NEXT_SLEEP"
done
