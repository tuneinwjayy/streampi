#!/bin/bash
# StreamPi auto-updater (runs as root from streampi-update.timer).
#  * pulls the RELEASE branch (not main), anonymously - no credentials live on the device
#  * never interrupts a live stream (retries on the next timer run)
#  * health-checks the new version and rolls back automatically if it fails
# Optional overrides in /etc/streampi/update.conf: REPO_URL, BRANCH, STREAMPI_USER
set -u

STREAMPI_USER="streampi"
REPO_URL="https://github.com/tuneinwjayy/streampi.git"
BRANCH="release"
[ -f /etc/streampi/update.conf ] && . /etc/streampi/update.conf

USER_HOME="$(getent passwd "$STREAMPI_USER" | cut -d: -f6)"
STATE_DIR="/var/lib/streampi"
REPO_DIR="$STATE_DIR/repo"          # root-owned: the streampi user can't tamper with what root installs
BACKUP_DIR="$STATE_DIR/backup"
LOG="/var/log/streampi-update.log"

log() { echo "$(date '+%F %T') - $*" >> "$LOG"; }

[ -n "$USER_HOME" ] || { log "user $STREAMPI_USER not found"; exit 1; }
mkdir -p "$STATE_DIR"
exec 9>"$STATE_DIR/update.lock"
flock -n 9 || { log "another update is running"; exit 0; }

# Don't restart anything while the person is live
if systemctl is-active --quiet stream.service && [ -f /tmp/stream_connected ]; then
    log "Stream is live, deferring update"
    exit 0
fi

if [ ! -d "$REPO_DIR/.git" ]; then
    rm -rf "$REPO_DIR"
    git clone --depth 1 --branch "$BRANCH" "$REPO_URL" "$REPO_DIR" >> "$LOG" 2>&1 || { log "clone failed"; exit 1; }
fi
git -C "$REPO_DIR" fetch --depth 1 origin "$BRANCH" >> "$LOG" 2>&1 || { log "fetch failed"; exit 1; }
REMOTE="$(git -C "$REPO_DIR" rev-parse FETCH_HEAD)"
INSTALLED="$(cat "$STATE_DIR/installed_commit" 2>/dev/null || true)"

if [ "$REMOTE" = "$INSTALLED" ]; then
    log "Already up to date (${REMOTE:0:8})"
    exit 0
fi
if [ "$REMOTE" = "$(cat "$STATE_DIR/bad_commit" 2>/dev/null || true)" ]; then
    log "Skipping ${REMOTE:0:8}: it failed its health check before"
    exit 0
fi
log "Update found: ${INSTALLED:0:8} -> ${REMOTE:0:8}"
git -C "$REPO_DIR" reset --hard FETCH_HEAD >> "$LOG" 2>&1
cd "$REPO_DIR" || exit 1

rm -rf "$BACKUP_DIR"; mkdir -p "$BACKUP_DIR"

# install_file SRC DEST MODE OWNER  (backs up DEST first so we can roll back)
install_file() {
    local src="$1" dest="$2" mode="$3" owner="$4"
    [ -f "$src" ] || { log "missing $src in release, skipping"; return 0; }
    if [ -e "$dest" ]; then
        mkdir -p "$BACKUP_DIR$(dirname "$dest")"
        cp -a "$dest" "$BACKUP_DIR$dest"
    fi
    install -D -m "$mode" -o "$owner" -g "$owner" "$src" "$dest"
}
install_unit() {
    local unit="$1" tmp
    tmp="$(mktemp)"
    sed "s|@USER@|$STREAMPI_USER|g; s|@HOME@|$USER_HOME|g" "$unit" > "$tmp"
    install_file "$tmp" "/etc/systemd/system/$unit" 644 root
    rm -f "$tmp"
}

for f in streampi-api.py routing-manager.sh stream-monitor.sh srtla-monitor.sh thumbnail-grabber.sh; do
    install_file "$f" "/usr/local/bin/$f" 755 root
done
install_file stream.sh "$USER_HOME/stream.sh" 755 "$STREAMPI_USER"
install_file srtla.sh  "$USER_HOME/srtla.sh"  755 "$STREAMPI_USER"
for f in index.html manifest.json sw.js icon.png icon-transparent.png; do
    install_file "$f" "/usr/local/share/streampi-web/$f" 644 root
done
install_file 99-tether-routing /etc/NetworkManager/dispatcher.d/99-tether-routing 755 root
for u in stream.service srtla.service streampi-web.service stream-monitor.service srtla-monitor.service \
         routing-manager.service thumbnail-grabber.service mediamtx.service; do
    [ -f "$u" ] && install_unit "$u"
done

# the API runs as the streampi user now; it needs journal access for the Logs screen
getent group systemd-journal > /dev/null && usermod -aG systemd-journal "$STREAMPI_USER"

systemctl daemon-reload
# only bounce stream/srtla if they were already running (we know the stream is not live)
for u in srtla.service stream.service; do
    systemctl is-active --quiet "$u" && systemctl restart "$u"
done
for u in streampi-web stream-monitor srtla-monitor routing-manager thumbnail-grabber; do
    systemctl restart "$u.service"
done

# Health check - roll back if the web API doesn't come up
healthy=1
for _ in $(seq 1 15); do
    if curl -fsS -m 3 http://127.0.0.1:8080/api/health > /dev/null 2>&1; then healthy=0; break; fi
    sleep 2
done

if [ "$healthy" -ne 0 ]; then
    log "Health check FAILED for ${REMOTE:0:8}, rolling back"
    cp -a "$BACKUP_DIR"/. /
    echo "$REMOTE" > "$STATE_DIR/bad_commit"
    systemctl daemon-reload
    for u in streampi-web stream-monitor srtla-monitor routing-manager thumbnail-grabber; do
        systemctl restart "$u.service"
    done
    for u in srtla.service stream.service; do
        systemctl is-active --quiet "$u" && systemctl restart "$u"
    done
    exit 1
fi

echo "$REMOTE" > "$STATE_DIR/installed_commit"
{ echo "$(cat VERSION 2>/dev/null || echo unknown)+${REMOTE:0:7}"; date +%Y-%m-%d; } > "$USER_HOME/version.txt"
chown "$STREAMPI_USER:$STREAMPI_USER" "$USER_HOME/version.txt"

# Replace the updater and its units last, atomically (bash is reading this very file)
install -m 755 update.sh /usr/local/bin/update.sh.new && mv -f /usr/local/bin/update.sh.new /usr/local/bin/update.sh
install -m 644 streampi-update.service /etc/systemd/system/streampi-update.service
install -m 644 streampi-update.timer /etc/systemd/system/streampi-update.timer
systemctl daemon-reload

log "Update complete (${REMOTE:0:8})"
