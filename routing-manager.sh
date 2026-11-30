#!/bin/bash
WIFI_NO_GW_COUNT=0

while true; do
    # Detect gateways for WiFi and tether
    WIFI_GW=$(ip route | grep "default" | grep "wlan0" | awk '{print $3}')
    USB_GW=$(ip route | grep "default" | grep "eth1"  | awk '{print $3}' | head -1)
    WIFI_IP=$(ip -4 addr show wlan0 2>/dev/null | grep inet | awk '{print $2}' | cut -d/ -f1)

    # Watchdog: WiFi has an IP but no gateway — likely a stale/broken connection
    if [ -n "$WIFI_IP" ] && [ -z "$WIFI_GW" ]; then
        WIFI_NO_GW_COUNT=$((WIFI_NO_GW_COUNT + 1))
        echo "WiFi has IP but no gateway (count: $WIFI_NO_GW_COUNT)"
        if [ "$WIFI_NO_GW_COUNT" -ge 3 ]; then
            echo "WiFi gateway missing for too long, forcing reconnect..."
            sudo nmcli device disconnect wlan0 2>/dev/null
            sleep 2
            sudo nmcli device connect wlan0 2>/dev/null
            sleep 5
            WIFI_GW=$(ip route | grep "default" | grep "wlan0" | awk '{print $3}')
            WIFI_NO_GW_COUNT=0
        fi
    else
        WIFI_NO_GW_COUNT=0
    fi

    # Delete ONLY wlan0 and eth1 default routes
    ip route | grep default | grep -E "wlan0|eth1" | while read _ via gw dev _; do
        sudo ip route del default via $gw dev $dev 2>/dev/null
    done

    # Re-add WiFi as primary (metric 100)
    if [ -n "$WIFI_GW" ]; then
        sudo ip route add default via $WIFI_GW dev wlan0 metric 100 2>/dev/null
    fi

    # Re-add tether as backup (metric 200)
    if [ -n "$USB_GW" ]; then
        sudo ip route add default via $USB_GW dev eth1 metric 200 2>/dev/null
        # TTL fix for Visible hotspot throttle bypass
        sudo iptables -t mangle -C POSTROUTING -o eth1 -j TTL --ttl-set 65 2>/dev/null || \
        sudo iptables -t mangle -I POSTROUTING 1 -o eth1 -j TTL --ttl-set 65
    fi

    sleep 3
done
