#!/bin/bash
# IRL routing manager.
#   WiFi (wlan0) is the primary default route (metric 100); the USB tether (eth1) is the backup (metric 200).
# The routes we manage are tagged "proto 201" so we never confuse them with NetworkManager's own routes.
# Nothing is deleted and re-added: a route is only changed when its gateway actually differs.
# (Per-source routing for the tether is handled separately by the NetworkManager dispatcher script.)

WIFI_IF="wlan0"; WIFI_METRIC=100
USB_IF="eth1";   USB_METRIC=200
PROTO=201
INTERVAL=3
WIFI_NO_GW_COUNT=0

# default routes on an interface as "<gateway> <proto|-> <metric>" lines
default_routes() {
    ip -4 route show default dev "$1" 2>/dev/null | awk '{
        gw=""; p="-"; m=0
        for (i=1; i<=NF; i++) {
            if ($i=="via") gw=$(i+1)
            if ($i=="proto") p=$(i+1)
            if ($i=="metric") m=$(i+1)
        }
        if (gw != "") print gw, p, m
    }'
}
managed_gw() { default_routes "$1" | awk -v ours="$PROTO" '$2 != ours && $2 != "-" {print $1; exit}'; }  # NetworkManager's route
ours_gw()    { default_routes "$1" | awk -v ours="$PROTO" '$2 == ours {print $1; exit}'; }               # the one we maintain

# One-time cleanup of the routes the previous version of this script added (untagged, metric 100/200)
cleanup_legacy() {
    local iface gw m
    for iface in "$WIFI_IF" "$USB_IF"; do
        default_routes "$iface" | while read -r gw p m; do
            if [ "$p" = "-" ] && { [ "$m" = "$WIFI_METRIC" ] || [ "$m" = "$USB_METRIC" ]; }; then
                ip route del default via "$gw" dev "$iface" metric "$m" 2>/dev/null \
                    && echo "$iface: removed legacy route via $gw (metric $m)"
            fi
        done
    done
}

# sync_route IFACE METRIC: make our route mirror NetworkManager's gateway, touching nothing if it already does
sync_route() {
    local iface="$1" metric="$2" want have
    # NetworkManager's own route already has our metric: leave it alone (replacing it would clobber it)
    if default_routes "$iface" | awk -v ours="$PROTO" -v m="$metric" '$2 != ours && $3 == m {f=1} END {exit !f}'; then
        return
    fi
    want=$(managed_gw "$iface")
    have=$(ours_gw "$iface")
    if [ -n "$want" ] && [ "$want" != "$have" ]; then
        if ip route replace default via "$want" dev "$iface" metric "$metric" proto "$PROTO"; then
            echo "$iface: default via $want (metric $metric)"
        else
            echo "$iface: FAILED to set default via $want"
        fi
    elif [ -z "$want" ] && [ -n "$have" ]; then
        ip route del default via "$have" dev "$iface" metric "$metric" proto "$PROTO" 2>/dev/null \
            && echo "$iface: removed stale default via $have"
    fi
}

cleanup_legacy

while true; do
    WIFI_IP=$(ip -4 -o addr show dev "$WIFI_IF" 2>/dev/null | awk '{print $4}' | cut -d/ -f1 | head -1)
    WIFI_GW=$(managed_gw "$WIFI_IF")

    # Watchdog: WiFi has an address but NetworkManager has no gateway for it: likely a broken connection
    if [ -n "$WIFI_IP" ] && [ -z "$WIFI_GW" ]; then
        WIFI_NO_GW_COUNT=$((WIFI_NO_GW_COUNT + 1))
        echo "WiFi has IP but no gateway (count: $WIFI_NO_GW_COUNT)"
        if [ "$WIFI_NO_GW_COUNT" -ge 3 ]; then
            echo "WiFi gateway missing for too long, forcing reconnect..."
            nmcli device disconnect "$WIFI_IF" 2>/dev/null
            sleep 2
            nmcli device connect "$WIFI_IF" 2>/dev/null
            sleep 5
            WIFI_NO_GW_COUNT=0
        fi
    else
        WIFI_NO_GW_COUNT=0
    fi

    sync_route "$WIFI_IF" "$WIFI_METRIC"
    sync_route "$USB_IF" "$USB_METRIC"

    # TTL fix for carrier hotspot throttling (only while the tether is up)
    if [ -n "$(managed_gw "$USB_IF")" ]; then
        iptables -t mangle -C POSTROUTING -o "$USB_IF" -j TTL --ttl-set 65 2>/dev/null || \
            iptables -t mangle -I POSTROUTING 1 -o "$USB_IF" -j TTL --ttl-set 65
    fi

    [ -n "${ROUTING_ONCE:-}" ] && break      # single pass, used by tests
    sleep "$INTERVAL"
done
