#!/bin/bash
STREAM_SERVICE="stream.service"
STATUS_FILE="/tmp/stream_status"

send_discord() {
    # Discord notifications disabled - bot not included in this version
    echo "[notify] $1"
}

check_bitrate() {
    PID=$(pgrep -f "gst-launch")
    if [ -z "$PID" ]; then
        echo "0"
        return
    fi
    RX1=$(( \
        $(cat /sys/class/net/wlan0/statistics/tx_bytes 2>/dev/null || echo 0) + \
        $(cat /sys/class/net/eth1/statistics/tx_bytes 2>/dev/null || echo 0) \
    ))
    sleep 2
    RX2=$(( \
        $(cat /sys/class/net/wlan0/statistics/tx_bytes 2>/dev/null || echo 0) + \
        $(cat /sys/class/net/eth1/statistics/tx_bytes 2>/dev/null || echo 0) \
    ))
    DIFF=$((RX2 - RX1))
    echo "$DIFF"
}

if [ ! -f "$STATUS_FILE" ]; then
    echo "unknown" > "$STATUS_FILE"
fi

LAST_STATUS=$(cat "$STATUS_FILE")

while true; do
    SERVICE_ACTIVE=$(systemctl is-active "$STREAM_SERVICE")
    if [ "$SERVICE_ACTIVE" != "active" ]; then
        if [ "$LAST_STATUS" != "down" ]; then
            rm -f /tmp/stream_connected
            send_discord "🔴 Stream is DOWN — service not running"
            echo "down" > "$STATUS_FILE"
            LAST_STATUS="down"
        fi
        sleep 10
        continue
    fi
    GST_PID=$(pgrep -f "gst-launch")
    if [ -z "$GST_PID" ]; then
        if [ "$LAST_STATUS" != "down" ]; then
            rm -f /tmp/stream_connected
            send_discord "🔴 Stream is DOWN — pipeline not running"
            echo "down" > "$STATUS_FILE"
            LAST_STATUS="down"
        fi
        sleep 10
        continue
    fi
    BYTES=$(check_bitrate)
    KBPS=$(( BYTES * 4 / 1024 ))
    if [ $KBPS -lt 0 ]; then KBPS=0; fi
    if [ "$BYTES" -lt 10000 ]; then
        STUCK_COUNT=$(( $(cat /tmp/stuck_count 2>/dev/null || echo 0) + 1 ))
        echo $STUCK_COUNT > /tmp/stuck_count
        if [ "$STUCK_COUNT" -ge 4 ] && [ "$LAST_STATUS" != "stuck" ]; then
            rm -f /tmp/stream_connected
            rm -f /tmp/stuck_count
            send_discord "⚠️ Stream may be stuck — no data sending (${KBPS} kbps)"
            echo "stuck" > "$STATUS_FILE"
            LAST_STATUS="stuck"
            sudo systemctl restart "$STREAM_SERVICE"
        fi
    else
        echo 0 > /tmp/stuck_count
        if [ "$LAST_STATUS" != "up" ]; then
            date +%s > /tmp/stream_connected
            send_discord "🟢 Stream is UP — streaming at ~${KBPS} kbps"
            echo "up" > "$STATUS_FILE"
            LAST_STATUS="up"
        fi
    fi
    sleep 15
done
