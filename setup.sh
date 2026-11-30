#!/bin/bash
# StreamPi flash script v2.1
#
# Required:   TAILSCALE_AUTH_KEY   (or you'll be prompted). Use a SINGLE-USE key per device.
# Optional:   SUPPORT_SSH_PUBKEY_FILE   public key file that may SSH in for remote support (opt-in)
#             SHEETS_WEBHOOK_URL        endpoint that receives the flash record (skipped if unset)
#             ENABLE_FUNNEL=0           keep the app tailnet-only instead of reachable from the internet
#
# No credentials are stored in this file.
set -eu
cd "$(dirname "$(readlink -f "$0")")"

echo "================================"
echo "   StreamPi Flash Script v2.1"
echo "================================"

STREAMPI_USER="streampi"
USER_HOME="/home/$STREAMPI_USER"
TAILSCALE_AUTH_KEY="${TAILSCALE_AUTH_KEY:-}"
SUPPORT_SSH_PUBKEY_FILE="${SUPPORT_SSH_PUBKEY_FILE:-}"
SHEETS_WEBHOOK_URL="${SHEETS_WEBHOOK_URL:-}"
ENABLE_FUNNEL="${ENABLE_FUNNEL:-1}"

if [ -z "$TAILSCALE_AUTH_KEY" ]; then
    read -rsp "Tailscale auth key (single-use recommended): " TAILSCALE_AUTH_KEY; echo
fi
[ -n "$TAILSCALE_AUTH_KEY" ] || { echo "A Tailscale auth key is required."; exit 1; }
if [ -n "$SUPPORT_SSH_PUBKEY_FILE" ] && [ ! -f "$SUPPORT_SSH_PUBKEY_FILE" ]; then
    echo "SUPPORT_SSH_PUBKEY_FILE not found: $SUPPORT_SSH_PUBKEY_FILE"; exit 1
fi

# Customer details (asked up front so a typo doesn't waste a flash)
read -rp "Enter customer name: " CUSTOMER_NAME
read -rp "Enter order number: " ORDER_NUMBER

render_unit() {   # fill in the user/home placeholders in a unit file
    sed "s|@USER@|$STREAMPI_USER|g; s|@HOME@|$USER_HOME|g" "$1" | sudo tee "/etc/systemd/system/$1" > /dev/null
}

# ---- user: no password login, minimal groups, NOT in the sudo group ----
if ! id "$STREAMPI_USER" &>/dev/null; then
    echo "Creating user $STREAMPI_USER..."
    sudo useradd -m -s /bin/bash "$STREAMPI_USER"
fi
sudo usermod -p '*' "$STREAMPI_USER"          # key-only; there is no password to guess
for g in audio video plugdev gpio systemd-journal netdev; do
    if getent group "$g" > /dev/null; then sudo usermod -aG "$g" "$STREAMPI_USER"; fi
done
sudo loginctl enable-linger "$STREAMPI_USER"

echo "Updating system..."
sudo apt-get update -y
sudo apt-get upgrade -y

echo "Installing dependencies..."
sudo apt-get install -y \
    python3-flask python3-requests python3-waitress python3-pip \
    gstreamer1.0-tools gstreamer1.0-plugins-base gstreamer1.0-plugins-good \
    gstreamer1.0-plugins-bad gstreamer1.0-plugins-ugly gstreamer1.0-libav \
    speedtest-cli iptables curl git network-manager pulseaudio pulseaudio-utils

echo "Installing Python packages..."
sudo pip install pywebpush py-vapid --break-system-packages --ignore-installed

echo "Installing Tailscale..."
curl -fsSL https://tailscale.com/install.sh | sh

sudo mkdir -p /usr/local/share/streampi-web /usr/local/etc /etc/streampi /var/lib/streampi

echo "Copying binaries..."
sudo install -m 755 srtla_send /usr/local/bin/srtla_send

echo "Installing MediaMTX (checksum verified)..."
MTX_VER="v1.9.1"
MTX_TGZ="mediamtx_${MTX_VER}_linux_arm64v8.tar.gz"
MTX_URL="https://github.com/bluenviron/mediamtx/releases/download/${MTX_VER}"
TMP_DIR="$(mktemp -d)"
wget -q -P "$TMP_DIR" "$MTX_URL/$MTX_TGZ" "$MTX_URL/checksums.sha256"
( cd "$TMP_DIR" && grep " $MTX_TGZ\$" checksums.sha256 | sha256sum -c - )
tar -xzf "$TMP_DIR/$MTX_TGZ" -C "$TMP_DIR" mediamtx
sudo install -m 755 "$TMP_DIR/mediamtx" /usr/local/bin/mediamtx
rm -rf "$TMP_DIR"

sudo tee /usr/local/etc/mediamtx.yml > /dev/null << 'MTXEOF'
logLevel: info
logDestinations: [stdout]

api: yes
apiAddress: 127.0.0.1:9997

hls: yes
hlsAddress: 127.0.0.1:8888
hlsAllowOrigin: '*'
hlsVariant: mpegts
hlsSegmentCount: 3
hlsSegmentDuration: 1s
hlsAlwaysRemux: yes

srt: yes
srtAddress: 127.0.0.1:8890

rtsp: no
rtmp: no
webrtc: no

paths:
  stream:
    source: publisher
MTXEOF

echo "Copying scripts and web files..."
for f in streampi-api.py routing-manager.sh stream-monitor.sh srtla-monitor.sh thumbnail-grabber.sh update.sh; do
    sudo install -m 755 "$f" "/usr/local/bin/$f"
done
sudo install -m 755 -o "$STREAMPI_USER" -g "$STREAMPI_USER" stream.sh "$USER_HOME/stream.sh"
sudo install -m 755 -o "$STREAMPI_USER" -g "$STREAMPI_USER" srtla.sh  "$USER_HOME/srtla.sh"
for f in index.html manifest.json sw.js icon.png icon-transparent.png; do
    sudo install -m 644 "$f" "/usr/local/share/streampi-web/$f"
done

echo "Creating config..."
sudo tee "$USER_HOME/stream.conf" > /dev/null << 'CONF'
STREAM_KEY=""
SRTLA_SERVER=""
SRTLA_PORT="5000"
CONF
sudo chown "$STREAMPI_USER:$STREAMPI_USER" "$USER_HOME/stream.conf"
sudo chmod 600 "$USER_HOME/stream.conf"
echo "[]" | sudo tee "$USER_HOME/push_subscriptions.json" > /dev/null
sudo chown "$STREAMPI_USER:$STREAMPI_USER" "$USER_HOME/push_subscriptions.json"
sudo chmod 600 "$USER_HOME/push_subscriptions.json"

echo "Generating VAPID keys..."
sudo -u "$STREAMPI_USER" env STREAMPI_HOME="$USER_HOME" python3 -c "
from py_vapid import Vapid
v = Vapid(); v.generate_keys(); v.save_key('$USER_HOME/vapid_private.pem'); print('VAPID keys generated')
" || echo "VAPID generation skipped"
sudo chmod 600 "$USER_HOME/vapid_private.pem" 2>/dev/null || true

# ---- random device PIN (shown once at the end; stored only as a salted hash) ----
DEVICE_PIN="$(python3 -c 'import secrets; print(secrets.randbelow(9000) + 1000)')"
sudo -u "$STREAMPI_USER" env STREAMPI_HOME="$USER_HOME" python3 /usr/local/bin/streampi-api.py --set-pin "$DEVICE_PIN"

echo "Installing services..."
for f in stream.service srtla.service streampi-web.service stream-monitor.service srtla-monitor.service \
         routing-manager.service thumbnail-grabber.service mediamtx.service; do
    render_unit "$f"
done

echo "Configuring network routing..."
sudo install -m 755 99-tether-routing /etc/NetworkManager/dispatcher.d/99-tether-routing
sudo install -d /etc/iproute2/rt_tables.d
echo "200 tether" | sudo tee /etc/iproute2/rt_tables.d/streampi.conf > /dev/null

echo "Configuring sudo (least privilege)..."
SUDOERS_TMP="$(mktemp)"
cat > "$SUDOERS_TMP" << SUDOEOF
$STREAMPI_USER ALL=(root) NOPASSWD: /usr/bin/systemctl start stream.service, /usr/bin/systemctl stop stream.service, /usr/bin/systemctl restart stream.service, /usr/bin/systemctl restart srtla.service, /usr/bin/nmcli, /sbin/reboot, /usr/sbin/reboot
SUDOEOF
sudo visudo -cf "$SUDOERS_TMP"
sudo install -m 440 -o root -g root "$SUDOERS_TMP" /etc/sudoers.d/streampi
rm -f "$SUDOERS_TMP"

echo "Enabling services..."
sudo systemctl daemon-reload
sudo systemctl enable stream.service srtla.service streampi-web.service stream-monitor.service \
    srtla-monitor.service routing-manager.service thumbnail-grabber.service mediamtx.service
sudo systemctl start streampi-web.service routing-manager.service mediamtx.service \
    stream-monitor.service srtla-monitor.service thumbnail-grabber.service

# ---- optional remote-support access (opt-in; tell the customer) ----
if [ -n "$SUPPORT_SSH_PUBKEY_FILE" ]; then
    sudo install -d -m 700 -o "$STREAMPI_USER" -g "$STREAMPI_USER" "$USER_HOME/.ssh"
    sudo touch "$USER_HOME/.ssh/authorized_keys"
    sudo grep -qxFf "$SUPPORT_SSH_PUBKEY_FILE" "$USER_HOME/.ssh/authorized_keys" \
        || sudo tee -a "$USER_HOME/.ssh/authorized_keys" < "$SUPPORT_SSH_PUBKEY_FILE" > /dev/null
    sudo chmod 600 "$USER_HOME/.ssh/authorized_keys"
    sudo chown -R "$STREAMPI_USER:$STREAMPI_USER" "$USER_HOME/.ssh"
    echo "Remote-support SSH key installed (make sure the customer knows this exists)."
fi

# ---- customer record (built with json.dumps so quotes in names can't break it) ----
FLASH_DATE="$(date +%Y-%m-%d)"
python3 - "$CUSTOMER_NAME" "$ORDER_NUMBER" "$(hostname)" "$FLASH_DATE" << 'PY' | sudo tee "$USER_HOME/customer.json" > /dev/null
import json, sys
n, o, h, d = sys.argv[1:5]
print(json.dumps({"customer_name": n, "order_number": o, "flash_date": d, "hostname": h}, indent=2))
PY
sudo chown "$STREAMPI_USER:$STREAMPI_USER" "$USER_HOME/customer.json"
printf '%s\n%s\n' "$(cat VERSION)" "$FLASH_DATE" | sudo tee "$USER_HOME/version.txt" > /dev/null
sudo chown "$STREAMPI_USER:$STREAMPI_USER" "$USER_HOME/version.txt"

# ---- auto updater ----
sudo install -m 644 streampi-update.service /etc/systemd/system/streampi-update.service
sudo install -m 644 streampi-update.timer /etc/systemd/system/streampi-update.timer
sudo systemctl daemon-reload
sudo systemctl enable --now streampi-update.timer

# ---- Tailscale ----
FUNNEL_URL="https://streampi-$(hostname).tail6bd46c.ts.net"
echo "Connecting to Tailscale..."
sudo tailscale up --authkey="$TAILSCALE_AUTH_KEY" --hostname="streampi-$(hostname)" --accept-routes
TAILSCALE_AUTH_KEY=""
sleep 5
if [ "$ENABLE_FUNNEL" = "1" ]; then
    sudo tailscale funnel --bg 8080
else
    sudo tailscale serve --bg 8080
fi

# ---- flash record (optional) ----
if [ -n "$SHEETS_WEBHOOK_URL" ]; then
    python3 - "$CUSTOMER_NAME" "$ORDER_NUMBER" "$FLASH_DATE" "streampi-$(hostname)" "$FUNNEL_URL" << 'PY' \
        | curl -fsS -L -m 20 -X POST -H 'Content-Type: application/json' --data @- "$SHEETS_WEBHOOK_URL" \
        > /dev/null && echo "Flash record posted." || echo "WARNING: could not post flash record"
import json, sys
n, o, d, h, u = sys.argv[1:6]
print(json.dumps({"customer_name": n, "order_number": o, "flash_date": d, "hostname": h, "tailscale_url": u}))
PY
fi

echo ""
echo "================================"
echo "   Flash Complete!"
echo "================================"
TAILSCALE_IP=$(tailscale ip -4 2>/dev/null || echo "connecting...")
LOCAL_IP=$(ip -4 -o addr show dev wlan0 2>/dev/null | awk '{print $4}' | cut -d/ -f1 | head -1)
echo "Device hostname: streampi-$(hostname)"
echo "Local IP:        http://${LOCAL_IP:-unknown}:8080"
echo "Tailscale IP:    http://$TAILSCALE_IP:8080"
[ "$ENABLE_FUNNEL" = "1" ] && echo "Customer app URL: $FUNNEL_URL"
echo ""
echo "  DEVICE PIN: $DEVICE_PIN   <- give this to the customer; it is not stored anywhere readable"
echo "================================"
