#!/bin/bash
# StreamPi video/audio pipeline.
# Config files are PARSED (never sourced), so nothing in them can execute code.

HOME_DIR="${STREAMPI_HOME:-$(dirname "$(readlink -f "$0")")}"
CONFIG="$HOME_DIR/stream.conf"
OVERRIDE="/tmp/stream_override"

STREAMPI_UID=$(id -u streampi 2>/dev/null || id -u)
export PULSE_RUNTIME_PATH="/run/user/${STREAMPI_UID}/pulse"
export DBUS_SESSION_BUS_ADDRESS="unix:path=/run/user/${STREAMPI_UID}/bus"

# load_kv FILE KEY...  -> sets only the listed keys from KEY="value" lines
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

is_int() { [[ "$1" =~ ^[0-9]+$ ]]; }
fail_wait() { echo "$1"; sleep "${2:-30}"; exit 1; }   # sleep so systemd doesn't spin on a bad config

[ -f "$CONFIG" ] || fail_wait "No config found, waiting..."
STREAM_KEY=""; VIDEO_DEVICE=""; AUDIO_DEVICES=""
load_kv "$CONFIG" STREAM_KEY VIDEO_DEVICE AUDIO_DEVICES
[ -n "$STREAM_KEY" ] || fail_wait "Not configured yet (no stream key), waiting..."
[[ "$STREAM_KEY" =~ ^[A-Za-z0-9._~:@/+=,%-]+$ ]] || fail_wait "Stream key has unsupported characters"
VIDEO_DEVICE="${VIDEO_DEVICE:-/dev/video0}"
[[ "$VIDEO_DEVICE" =~ ^/dev/[A-Za-z0-9._/-]+$ ]] || fail_wait "Invalid VIDEO_DEVICE"

# Resolution / bitrate: manual override if valid, otherwise automatic
BITRATE=""; RES_W=""; RES_H=""
if [ -f "$OVERRIDE" ]; then
    load_kv "$OVERRIDE" BITRATE RES_W RES_H
    if ! { is_int "$BITRATE" && is_int "$RES_W" && is_int "$RES_H"; }; then
        echo "Ignoring invalid override file"
        BITRATE=""; RES_W=""; RES_H=""
    fi
fi
if [ -z "$BITRATE" ]; then
    WIFI=$(ip -4 -o addr show dev wlan0 2>/dev/null | awk '{print $4}')
    ETH=$(ip -4 -o addr show dev eth1 2>/dev/null | awk '{print $4}')
    if [ -n "$WIFI" ] && [ -n "$ETH" ]; then
        BITRATE=2500000; RES_W=1920; RES_H=1080
    else
        BITRATE=1500000; RES_W=1280; RES_H=720
    fi
fi

# Wait (up to 30s) for the audio server and the capture device instead of a fixed sleep
for _ in $(seq 1 30); do pactl info >/dev/null 2>&1 && break; sleep 1; done
for _ in $(seq 1 30); do [ -e "$VIDEO_DEVICE" ] && break; sleep 1; done
[ -e "$VIDEO_DEVICE" ] || fail_wait "Video device $VIDEO_DEVICE not found" 10

# Audio inputs: AUDIO_DEVICES from stream.conf (comma separated) or every non-monitor source
AUDIO_SRC=()
if [ -n "$AUDIO_DEVICES" ]; then
    IFS=',' read -r -a AUDIO_SRC <<< "$AUDIO_DEVICES"
else
    mapfile -t AUDIO_SRC < <(pactl list short sources 2>/dev/null | awk '$2 !~ /\.monitor$/ {print $2}')
fi
VALID_AUDIO=()
for dev in "${AUDIO_SRC[@]}"; do
    [[ "$dev" =~ ^[A-Za-z0-9._:-]+$ ]] && VALID_AUDIO+=("$dev")
done

echo "Starting stream at ${BITRATE} bps ${RES_W}x${RES_H}, video=${VIDEO_DEVICE}, audio sources=${#VALID_AUDIO[@]}"

args=(-e)
args+=(audiomixer name=mix ! audioconvert ! audioresample ! avenc_aac bitrate=128000 ! aacparse ! queue ! mux.)
if [ "${#VALID_AUDIO[@]}" -eq 0 ]; then
    echo "No audio source found - streaming silence"
    args+=(audiotestsrc is-live=true wave=silence ! queue ! mix.)
else
    for dev in "${VALID_AUDIO[@]}"; do
        args+=(pulsesrc "device=$dev" ! queue ! mix.)
    done
fi
args+=(v4l2src "device=$VIDEO_DEVICE" ! "image/jpeg,width=${RES_W},height=${RES_H},framerate=30/1" ! jpegdec !
       queue ! videoconvert ! v4l2h264enc "extra-controls=controls,video_bitrate=${BITRATE}" !
       'video/x-h264,profile=baseline,level=(string)4' ! h264parse config-interval=-1 ! queue ! mux.)
args+=(mpegtsmux name=mux ! tee name=t)
args+=(t. ! queue ! srtsink "uri=srt://127.0.0.1:5001?mode=caller&streamid=${STREAM_KEY}&latency=4000")
args+=(t. ! queue ! srtsink "uri=srt://127.0.0.1:8890?mode=caller&streamid=publish:stream" sync=false async=false wait-for-connection=false)

exec gst-launch-1.0 "${args[@]}"
