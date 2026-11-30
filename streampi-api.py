#!/usr/bin/env python3
"""StreamPi control API.

Security model
  * Every endpoint except the static UI files and the PIN check requires a signed
    session cookie that is only issued after a correct PIN.
  * PIN attempts are rate limited globally with an escalating lockout.
  * No user input is ever passed through a shell; all commands use argument lists
    and all values written to config files are validated against whitelists.
"""
import base64
import datetime
import hashlib
import hmac
import json
import os
import pwd
import re
import secrets
import subprocess
import sys
import threading
import time

from flask import Flask, Response, jsonify, request, send_file, send_from_directory
from itsdangerous import BadSignature, SignatureExpired, URLSafeTimedSerializer

app = Flask(__name__)


def find_home():
    env = os.environ.get('STREAMPI_HOME')
    if env:
        return env
    try:
        return pwd.getpwnam('streampi').pw_dir
    except KeyError:
        return '/home/streampi'


HOME = find_home()
WEB_DIR = '/usr/local/share/streampi-web'
CONFIG_FILE = os.path.join(HOME, 'stream.conf')
SUBSCRIPTIONS_FILE = os.path.join(HOME, 'push_subscriptions.json')
VAPID_PRIVATE_KEY = os.path.join(HOME, 'vapid_private.pem')
PIN_FILE = os.path.join(HOME, 'pin.txt')
SECRET_FILE = os.path.join(HOME, '.api_secret')
VAPID_CLAIMS = {"sub": "mailto:streampi@streampi.local"}

SESSION_COOKIE = 'sp_session'
SESSION_MAX_AGE = 30 * 24 * 3600
PUBLIC_PATHS = {
    '/', '/manifest.json', '/sw.js', '/icon.png', '/icon-transparent.png',
    '/api/vapid-public-key', '/api/pin/check', '/api/auth/status', '/api/health',
}

# ---------------------------------------------------------------- validation
RE_STREAM_KEY = re.compile(r'^[A-Za-z0-9._~:@/+=,%-]{1,256}$')
RE_HOST = re.compile(r'^[A-Za-z0-9]([A-Za-z0-9.-]{0,251}[A-Za-z0-9])?$')
RE_EXTRA_VALUE = re.compile(r'^[A-Za-z0-9._:,/@+=-]{0,512}$')
EXTRA_CONFIG_KEYS = ('VIDEO_DEVICE', 'AUDIO_DEVICES')   # preserved when config is rewritten


def to_int(value, lo, hi):
    try:
        n = int(value)
    except (TypeError, ValueError):
        return None
    return n if lo <= n <= hi else None


def body():
    data = request.get_json(silent=True)
    return data if isinstance(data, dict) else {}


# ------------------------------------------------------------------- helpers
def read_text(path, default=''):
    try:
        with open(path, 'r') as f:
            return f.read()
    except OSError:
        return default


def write_private(path, data):
    """Write a file readable only by its owner (owner is kept if the file exists)."""
    with os.fdopen(os.open(path, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600), 'w') as f:
        os.fchmod(f.fileno(), 0o600)
        f.write(data)


def run(args, timeout=20):
    """Run a command WITHOUT a shell and return stdout+stderr ('' on failure)."""
    try:
        r = subprocess.run(args, capture_output=True, text=True, timeout=timeout)
        return r.stdout + r.stderr
    except (subprocess.TimeoutExpired, OSError):
        return ''


def sudo(*args, timeout=20):
    return run(['sudo', '-n', *args], timeout=timeout)


def service_state(unit):
    return run(['systemctl', 'is-active', unit]).strip()


def iface_addr(iface):
    """First IPv4 address of an interface in CIDR form ('' if none)."""
    m = re.search(r'inet (\S+)', run(['ip', '-4', '-o', 'addr', 'show', 'dev', iface]))
    return m.group(1) if m else ''


def cpu_percent():
    def sample():
        with open('/proc/stat') as f:
            vals = [int(x) for x in f.readline().split()[1:]]
        return vals[3] + vals[4], sum(vals)
    try:
        i1, t1 = sample()
        time.sleep(0.3)
        i2, t2 = sample()
        dt = t2 - t1
        return f"{100 * (1 - (i2 - i1) / dt):.1f}" if dt else "0.0"
    except (OSError, ValueError, IndexError):
        return ""


def get_stream_uptime():
    try:
        connected_ts = int(read_text('/tmp/stream_connected').strip())
    except ValueError:
        return "not live yet"
    diff = max(0, int(datetime.datetime.now().timestamp()) - connected_ts)
    return f"{diff // 3600}h {(diff % 3600) // 60}m"


# -------------------------------------------------------------------- config
def read_config():
    config = {"STREAM_KEY": "", "SRTLA_SERVER": "", "SRTLA_PORT": "5000"}
    for line in read_text(CONFIG_FILE).splitlines():
        if '=' in line:
            k, v = line.split('=', 1)
            config[k.strip()] = v.strip().strip('"')
    return config


def write_config(stream_key, srtla_server, srtla_port):
    existing = read_config()
    lines = [f'STREAM_KEY="{stream_key}"', f'SRTLA_SERVER="{srtla_server}"', f'SRTLA_PORT="{srtla_port}"']
    for k in EXTRA_CONFIG_KEYS:       # keep hand-edited hardware settings
        v = existing.get(k, '')
        if v and RE_EXTRA_VALUE.match(v):
            lines.append(f'{k}="{v}"')
    write_private(CONFIG_FILE, '\n'.join(lines) + '\n')


# ---------------------------------------------------------------------- auth
_secret_lock = threading.Lock()
_auth_lock = threading.Lock()
_fails = {'n': 0, 'until': 0.0, 'last': 0.0}


def rotate_secret():
    secret = secrets.token_hex(32)
    write_private(SECRET_FILE, secret)
    return secret


def get_secret():
    with _secret_lock:
        s = read_text(SECRET_FILE).strip()
        return s if len(s) >= 32 else rotate_secret()


def hash_pin(pin):
    salt = secrets.token_bytes(16)
    digest = hashlib.pbkdf2_hmac('sha256', pin.encode(), salt, 200_000)
    return f"pbkdf2${salt.hex()}${digest.hex()}"


def verify_pin(pin, stored):
    if stored.startswith('pbkdf2$'):
        try:
            _, salt_hex, digest_hex = stored.split('$')
            calc = hashlib.pbkdf2_hmac('sha256', pin.encode(), bytes.fromhex(salt_hex), 200_000)
            return hmac.compare_digest(calc.hex(), digest_hex)
        except ValueError:
            return False
    return hmac.compare_digest(pin.encode(), stored.encode())   # legacy plaintext pin.txt


def stored_pin():
    p = read_text(PIN_FILE).strip()
    if p:
        return p
    # Fail closed: never fall back to a well-known default PIN.
    pin = str(secrets.randbelow(9000) + 1000)
    write_private(PIN_FILE, hash_pin(pin))
    try:
        write_private(os.path.join(HOME, 'initial_pin.txt'), pin + '\n')
    except OSError:
        pass
    print(f"No PIN was set; generated one and saved it to {HOME}/initial_pin.txt", flush=True)
    return read_text(PIN_FILE).strip()


def lock_remaining():
    with _auth_lock:
        return max(0, int(_fails['until'] - time.time() + 0.999))


def record_failure():
    with _auth_lock:
        now = time.time()
        if now - _fails['last'] > 3600:
            _fails['n'] = 0
        _fails['n'] += 1
        _fails['last'] = now
        if _fails['n'] >= 5:   # 5th failure: 60s, then doubling, capped at 1 hour
            _fails['until'] = now + min(3600, 60 * 2 ** (_fails['n'] - 5))


def record_success():
    with _auth_lock:
        _fails.update(n=0, until=0.0, last=0.0)


def issue_session(resp):
    token = URLSafeTimedSerializer(get_secret(), salt='streampi-session').dumps({'v': 1})
    secure = request.is_secure or request.headers.get('X-Forwarded-Proto', '') == 'https'
    resp.set_cookie(SESSION_COOKIE, token, max_age=SESSION_MAX_AGE, httponly=True,
                    samesite='Strict', secure=secure, path='/')
    return resp


def is_authed():
    token = request.cookies.get(SESSION_COOKIE)
    if not token:
        return False
    try:
        URLSafeTimedSerializer(get_secret(), salt='streampi-session').loads(token, max_age=SESSION_MAX_AGE)
        return True
    except (BadSignature, SignatureExpired):
        return False


def try_pin(pin):
    """Returns (ok, error_message, http_status). Applies the lockout policy."""
    wait = lock_remaining()
    if wait:
        return False, f"Too many attempts. Try again in {wait}s", 429
    if isinstance(pin, str) and re.fullmatch(r'\d{4}', pin) and verify_pin(pin, stored_pin()):
        record_success()
        return True, '', 200
    record_failure()
    wait = lock_remaining()
    if wait:
        return False, f"Too many attempts. Try again in {wait}s", 429
    return False, "Incorrect PIN", 200


@app.before_request
def require_auth():
    if request.path in PUBLIC_PATHS:
        return None
    if not is_authed():
        return jsonify({"error": "unauthorized"}), 401
    return None


@app.after_request
def security_headers(resp):
    resp.headers['X-Content-Type-Options'] = 'nosniff'
    resp.headers['X-Frame-Options'] = 'DENY'
    resp.headers['Referrer-Policy'] = 'no-referrer'
    if request.path.startswith('/api/'):
        resp.headers['Cache-Control'] = 'no-store'
    return resp


# ---------------------------------------------------------------------- push
def load_subscriptions():
    try:
        return json.loads(read_text(SUBSCRIPTIONS_FILE) or '[]')
    except ValueError:
        return []


def save_subscriptions(subs):
    write_private(SUBSCRIPTIONS_FILE, json.dumps(subs))


def ensure_vapid():
    if os.path.exists(VAPID_PRIVATE_KEY):
        return
    try:
        from py_vapid import Vapid
        v = Vapid()
        v.generate_keys()
        v.save_key(VAPID_PRIVATE_KEY)
        os.chmod(VAPID_PRIVATE_KEY, 0o600)
    except Exception as e:
        print(f"VAPID key generation failed: {e}", flush=True)


_vapid_public = None


def get_vapid_public_key():
    """Derive the public key from this device's private key so the two always match."""
    global _vapid_public
    if _vapid_public:
        return _vapid_public
    from cryptography.hazmat.primitives.serialization import Encoding, PublicFormat
    from py_vapid import Vapid
    v = Vapid.from_file(VAPID_PRIVATE_KEY)
    raw = v.public_key.public_bytes(Encoding.X962, PublicFormat.UncompressedPoint)
    _vapid_public = base64.urlsafe_b64encode(raw).rstrip(b'=').decode()
    return _vapid_public


def send_push(title, body_text, icon='/icon.png'):
    try:
        from pywebpush import webpush
        subs = load_subscriptions()
        dead = []
        for sub in subs:
            try:
                webpush(subscription_info=sub,
                        data=json.dumps({"title": title, "body": body_text, "icon": icon}),
                        vapid_private_key=VAPID_PRIVATE_KEY, vapid_claims=dict(VAPID_CLAIMS))
            except Exception as e:
                if '410' in str(e) or '404' in str(e):
                    dead.append(sub)
        if dead:
            save_subscriptions([s for s in subs if s not in dead])
    except Exception as e:
        print(f"Push error: {e}", flush=True)


# ------------------------------------------------------------- static / auth
@app.route('/')
def index():
    return send_from_directory(WEB_DIR, 'index.html')


@app.route('/manifest.json')
def manifest():
    return send_from_directory(WEB_DIR, 'manifest.json')


@app.route('/sw.js')
def sw():
    return send_from_directory(WEB_DIR, 'sw.js')


@app.route('/icon.png')
def icon():
    return send_from_directory(WEB_DIR, 'icon.png')


@app.route('/icon-transparent.png')
def icon_transparent():
    return send_from_directory(WEB_DIR, 'icon-transparent.png')


@app.route('/api/health')
def health():
    return jsonify({"ok": True})


@app.route('/api/auth/status')
def auth_status():
    return jsonify({"authed": is_authed()})


@app.route('/api/pin/check', methods=['POST'])
def check_pin():
    ok, error, status = try_pin(body().get('pin', ''))
    if not ok:
        return jsonify({"success": False, "error": error}), status
    must_change = verify_pin('0000', stored_pin())
    return issue_session(jsonify({"success": True, "must_change": must_change}))


@app.route('/api/pin/change', methods=['POST'])
def change_pin():
    data = body()
    new_pin = data.get('new_pin', '')
    ok, error, status = try_pin(data.get('current_pin', ''))
    if not ok:
        return jsonify({"success": False, "error": "Current PIN incorrect" if status == 200 else error}), status
    if not (isinstance(new_pin, str) and re.fullmatch(r'\d{4}', new_pin)):
        return jsonify({"success": False, "error": "PIN must be 4 digits"})
    if new_pin == '0000':
        return jsonify({"success": False, "error": "Choose a PIN other than 0000"})
    write_private(PIN_FILE, hash_pin(new_pin))
    rotate_secret()   # signs out every other session
    return issue_session(jsonify({"success": True}))


@app.route('/api/auth/logout', methods=['POST'])
def logout():
    rotate_secret()
    resp = jsonify({"success": True})
    resp.delete_cookie(SESSION_COOKIE, path='/')
    return resp


# ---------------------------------------------------------------------- push
@app.route('/api/vapid-public-key')
def vapid_public_key():
    try:
        return jsonify({"key": get_vapid_public_key()})
    except Exception as e:
        print(f"VAPID key unavailable: {e}", flush=True)
        return jsonify({"error": "push not available"}), 503


@app.route('/api/push/subscribe', methods=['POST'])
def push_subscribe():
    sub = request.get_json(silent=True)
    if not isinstance(sub, dict) or not str(sub.get('endpoint', '')).startswith('https://'):
        return jsonify({"error": "invalid subscription"}), 400
    subs = load_subscriptions()
    if sub not in subs and len(subs) < 20:
        subs.append(sub)
        save_subscriptions(subs)
    return jsonify({"success": True})


@app.route('/api/push/unsubscribe', methods=['POST'])
def push_unsubscribe():
    sub = request.get_json(silent=True)
    subs = load_subscriptions()
    if sub in subs:
        subs.remove(sub)
        save_subscriptions(subs)
    return jsonify({"success": True})


@app.route('/api/push/test', methods=['POST'])
def push_test():
    send_push("🧪 StreamPi Test", "Push notifications are working!")
    return jsonify({"success": True})


# -------------------------------------------------------------------- status
@app.route('/api/status')
def status():
    override_exists = os.path.exists('/tmp/stream_override')
    config = read_config()
    try:
        customer = json.loads(read_text(os.path.join(HOME, 'customer.json')) or '{}')
    except ValueError:
        customer = {}
    version = (read_text(os.path.join(HOME, 'version.txt')).strip().split('\n') or ['unknown'])[0] or 'unknown'
    temp = run(['vcgencmd', 'measure_temp']).strip().replace("temp=", "")
    return jsonify({
        "stream": service_state('stream.service'),
        "srtla": service_state('srtla.service'),
        "temp": temp,
        "cpu": cpu_percent(),
        "wifi": iface_addr('wlan0'),
        "tether": iface_addr('eth1'),
        "uptime": get_stream_uptime(),
        "override": override_exists,
        "override_info": read_text('/tmp/stream_override').strip() if override_exists else "",
        "configured": bool(config["STREAM_KEY"] and config["SRTLA_SERVER"]),
        "tailscale_ip": run(['tailscale', 'ip', '-4']).strip(),
        "customer_name": customer.get("customer_name", ""),
        "order_number": customer.get("order_number", ""),
        "version": version,
    })


@app.route('/api/config', methods=['GET'])
def get_config():
    config = read_config()
    key = config["STREAM_KEY"]
    masked = key[:6] + "••••••••" + key[-4:] if len(key) > 10 else "not set"
    return jsonify({
        "stream_key_masked": masked,
        "srtla_server": config["SRTLA_SERVER"],
        "srtla_port": config["SRTLA_PORT"],
        "configured": bool(config["STREAM_KEY"] and config["SRTLA_SERVER"]),
    })


@app.route('/api/config', methods=['POST'])
def save_config():
    data = body()
    stream_key = str(data.get('stream_key', '')).strip()
    srtla_server = str(data.get('srtla_server', '')).strip()
    srtla_port = to_int(str(data.get('srtla_port', '5000')).strip(), 1, 65535)
    if not stream_key or not srtla_server:
        return jsonify({"error": "Stream key and SRTLA server are required"}), 400
    if not RE_STREAM_KEY.match(stream_key):
        return jsonify({"error": "Stream key contains unsupported characters"}), 400
    if not RE_HOST.match(srtla_server):
        return jsonify({"error": "Invalid SRTLA server address"}), 400
    if srtla_port is None:
        return jsonify({"error": "Port must be 1-65535"}), 400
    write_config(stream_key, srtla_server, str(srtla_port))
    sudo('systemctl', 'restart', 'srtla.service')
    time.sleep(2)
    sudo('systemctl', 'restart', 'stream.service')
    time.sleep(3)
    return jsonify({"success": True, "status": service_state('stream.service')})


# ------------------------------------------------------------ stream control
@app.route('/api/stream/<action>', methods=['POST'])
def stream_action(action):
    if action not in ('start', 'stop', 'restart'):
        return jsonify({"error": "unknown action"}), 404
    sudo('systemctl', action, 'stream.service')
    time.sleep({'start': 3, 'stop': 2, 'restart': 5}[action])
    return jsonify({"status": service_state('stream.service')})


@app.route('/api/restartall', methods=['POST'])
def restart_all():
    sudo('systemctl', 'restart', 'srtla.service')
    time.sleep(2)
    sudo('systemctl', 'restart', 'stream.service')
    time.sleep(5)
    return jsonify({"stream": service_state('stream.service'), "srtla": service_state('srtla.service')})


@app.route('/api/bitrate', methods=['POST'])
def set_bitrate():
    data = body()
    bitrate = to_int(data.get('bitrate'), 200_000, 12_000_000)
    width = to_int(data.get('width'), 320, 3840)
    height = to_int(data.get('height'), 240, 2160)
    if None in (bitrate, width, height):
        return jsonify({"error": "invalid bitrate or resolution"}), 400
    with open('/tmp/stream_override', 'w') as f:
        f.write(f'BITRATE={bitrate}\nRES_W={width}\nRES_H={height}\n')
    sudo('systemctl', 'restart', 'stream.service')
    time.sleep(5)
    return jsonify({"status": service_state('stream.service')})


@app.route('/api/bitrate/auto', methods=['POST'])
def auto_bitrate():
    try:
        os.remove('/tmp/stream_override')
    except FileNotFoundError:
        pass
    sudo('systemctl', 'restart', 'stream.service')
    time.sleep(5)
    return jsonify({"status": service_state('stream.service')})


# ---------------------------------------------------------------------- wifi
@app.route('/api/wifi/on', methods=['POST'])
def wifi_on():
    sudo('nmcli', 'radio', 'wifi', 'on')
    time.sleep(5)
    return jsonify({"wifi": iface_addr('wlan0')})


@app.route('/api/wifi/off', methods=['POST'])
def wifi_off():
    if not iface_addr('eth1'):
        return jsonify({"error": "Tether not connected — cannot turn off WiFi"}), 400
    sudo('nmcli', 'radio', 'wifi', 'off')
    return jsonify({"success": True})


def split_nmcli(line):
    """Split nmcli --terse output on unescaped ':'."""
    parts, cur, esc = [], '', False
    for ch in line:
        if esc:
            cur += ch
            esc = False
        elif ch == '\\':
            esc = True
        elif ch == ':':
            parts.append(cur)
            cur = ''
        else:
            cur += ch
    parts.append(cur)
    return parts


@app.route('/api/networks')
def networks():
    sudo('nmcli', 'device', 'wifi', 'rescan', 'ifname', 'wlan0')
    time.sleep(5)
    out = run(['nmcli', '-t', '-f', 'SSID,SIGNAL,SECURITY', 'device', 'wifi', 'list', 'ifname', 'wlan0'])
    seen, result = set(), []
    for line in out.splitlines():
        parts = split_nmcli(line)
        ssid = parts[0].strip() if parts else ''
        if not ssid or ssid in seen:
            continue
        seen.add(ssid)
        result.append({"ssid": ssid,
                       "signal": parts[1] if len(parts) > 1 and parts[1] else "?",
                       "security": parts[2] if len(parts) > 2 and parts[2] else "--"})
    return jsonify(result)


@app.route('/api/wifi/connect', methods=['POST'])
def connect_wifi():
    data = body()
    ssid = data.get('ssid')
    password = data.get('password', '')
    if not isinstance(ssid, str) or not 1 <= len(ssid.encode()) <= 32 or ssid.startswith('-') \
            or any(ord(c) < 32 for c in ssid):
        return jsonify({"error": "Invalid network name"}), 400
    if not isinstance(password, str) or len(password) > 64 or any(ord(c) < 32 for c in password):
        return jsonify({"error": "Invalid password"}), 400
    cmd = ['nmcli', '--wait', '30', 'device', 'wifi', 'connect', ssid]
    if password:
        cmd += ['password', password]
    cmd += ['ifname', 'wlan0']
    sudo(*cmd, timeout=45)
    time.sleep(5)
    wlan = iface_addr('wlan0')
    return jsonify({"wifi": wlan, "connected": bool(wlan)})


# ------------------------------------------------------------------- tools
@app.route('/api/speedtest')
def speedtest():
    results, total_down, total_up = [], 0.0, 0.0
    for iface, label in {"wlan0": "WiFi", "eth1": "Tether"}.items():
        ip = iface_addr(iface).split('/')[0]
        if not ip:
            continue
        output = run(['speedtest-cli', '--simple', '--source', ip], timeout=120)
        down = up = None
        for line in output.strip().split("\n"):
            if "Download" in line:
                down = line.split(":")[1].strip()
            elif "Upload" in line:
                up = line.split(":")[1].strip()
        if down and up:
            try:
                total_down += float(down.split()[0])
                total_up += float(up.split()[0])
            except ValueError:
                pass
            results.append({"label": label, "down": down, "up": up})
        else:
            results.append({"label": label, "error": True})
    return jsonify({"results": results, "total_down": round(total_down, 2), "total_up": round(total_up, 2)})


@app.route('/api/logs')
def logs():
    return jsonify({"logs": run(['journalctl', '-u', 'stream.service', '-n', '20', '--no-pager'])})


@app.route('/api/preview')
def preview():
    path = '/tmp/preview.jpg'
    if not os.path.exists(path):
        return jsonify({'error': 'no preview'}), 404
    return send_file(path, mimetype='image/jpeg')


@app.route('/api/reboot', methods=['POST'])
def reboot():
    threading.Timer(1.0, lambda: sudo('reboot')).start()   # let the response go out first
    return jsonify({"success": True})


@app.route('/api/customer')
def customer():
    try:
        return jsonify(json.loads(read_text(os.path.join(HOME, 'customer.json'))))
    except ValueError:
        return jsonify({"customer_name": "Unknown", "order_number": "N/A", "flash_date": "", "hostname": ""})


@app.route('/api/version')
def version():
    lines = read_text(os.path.join(HOME, 'version.txt')).strip().split('\n')
    return jsonify({"version": lines[0] or "unknown", "date": lines[1] if len(lines) > 1 else ""})


RE_HLS_PATH = re.compile(r'^[A-Za-z0-9_\-./]+$')


@app.route('/hls/<path:filename>')
def hls_proxy(filename):
    if '..' in filename or not RE_HLS_PATH.match(filename):
        return jsonify({"error": "bad path"}), 400
    import requests as req
    try:
        r = req.get(f'http://127.0.0.1:8888/{filename}', stream=True, timeout=(3, 15))
    except req.RequestException:
        return jsonify({"error": "stream unavailable"}), 502
    return Response(r.iter_content(chunk_size=8192), status=r.status_code,
                    content_type=r.headers.get('Content-Type', 'application/octet-stream'))


def main():
    if len(sys.argv) >= 3 and sys.argv[1] == '--set-pin':     # used by setup.sh
        pin = sys.argv[2]
        if not re.fullmatch(r'\d{4}', pin):
            sys.exit("PIN must be 4 digits")
        write_private(PIN_FILE, hash_pin(pin))
        rotate_secret()
        print("PIN set")
        return
    ensure_vapid()
    try:
        from waitress import serve
    except ImportError:
        app.run(host='0.0.0.0', port=8080, debug=False, threaded=True)
    else:
        serve(app, host='0.0.0.0', port=8080, threads=8)


if __name__ == '__main__':
    main()
