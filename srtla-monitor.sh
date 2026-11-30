#!/bin/bash
STATUS_FILE="/tmp/srtla_status"

send_discord() {
    # Discord notifications disabled - bot not included in this version
    echo "[notify] $1"
}

get_status() {
    WIFI=$(ip addr show wlan0 2>/dev/null | grep 'inet ' | awk '{print $2}')
    USB=$(ip addr show eth1 2>/dev/null | grep 'inet ' | awk '{print $2}')
    if [ -n "$WIFI" ] && [ -n "$USB" ]; then
        echo "both"
    elif [ -n "$WIFI" ]; then
        echo "wifi"
    elif [ -n "$USB" ]; then
        echo "usb"
    else
        echo "none"
    fi
}

if [ ! -f "$STATUS_FILE" ]; then
    echo "unknown" > "$STATUS_FILE"
fi

LAST_STATUS=$(cat "$STATUS_FILE")

while true; do
    CURRENT=$(get_status)
    if [ "$CURRENT" != "$LAST_STATUS" ]; then
        case $CURRENT in
            both) send_discord "🟢 SRTLA: WiFi + Tether active — full bonding enabled" ;;
            wifi) send_discord "🟡 SRTLA: WiFi only — tether disconnected" ;;
            usb)  send_discord "🟠 SRTLA: Tether only — WiFi disconnected" ;;
            none) send_discord "🔴 SRTLA: No active connections — bonding offline" ;;
        esac
        echo "$CURRENT" > "$STATUS_FILE"
        LAST_STATUS="$CURRENT"
    fi
    sleep 5
done
