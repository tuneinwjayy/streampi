# StreamPi hardening pass 1 (v2.1)

## Do these BEFORE shipping this code
1. **Revoke the credentials that were in the old repo**: the GitHub token in `update.sh`, the Tailscale auth key in
   `setup.sh`, and rotate/replace the Google Apps Script URL. Removing them from the code is not enough, they are in git
   history and on every customer device. The token also gave read/write access to this repo, and every device
   auto-installs `main` as root, so anyone holding it could push code to all customers.
2. If the repo is (or was) public, rewrite history or publish from a fresh repo.
3. Create the `release` branch. Devices now update from `release`, not `main`.
   `git branch release && git push -u origin release`; merge to it only after testing on a unit.

## What changed
| File | Change |
|---|---|
| `streampi-api.py` | Server-side auth (HttpOnly signed cookie after PIN), global PIN lockout (5 tries, then 1m/2m/4m...1h), PIN stored as salted PBKDF2, no `0000` fallback. Every `run_cmd(shell=True)` replaced by argument lists. Whitelist validation for stream key / server / port / bitrate / resolution / SSID. Config files written 0600 and keep hand-set `VIDEO_DEVICE` / `AUDIO_DEVICES`. VAPID public key derived from the device's own private key (push now works). WiFi list handles SSIDs with spaces. HLS proxy validates the path and passes status codes. Runs under waitress when installed. New: `/api/health`, `/api/auth/status`, `/api/auth/logout`, `--set-pin`. |
| `index.html` | Uses the server session (any 401 shows the PIN screen). Removed the client-only `sessionStorage` unlock and the duplicate `checkPin`. Shows lockout messages. |
| `stream.sh` / `srtla.sh` | Config and override files are parsed, never `source`d. No hardcoded username. Waits for the audio server / capture device instead of `sleep 15`. Audio inputs auto-detected (or `AUDIO_DEVICES=` in `stream.conf`); falls back to silence. `srtla.sh` no longer spams while no interface is up. |
| `update.sh` | No credentials, anonymous HTTPS, `release` branch. Skips while live. Installs units and files with the right user paths, health-checks `/api/health`, rolls back and remembers the bad commit. Source clone moved to root-owned `/var/lib/streampi/repo`. Updates itself atomically. |
| `setup.sh` | No secrets in the file (Tailscale key from env/prompt; Sheets URL optional env). Random per-device PIN printed once. `streampi` has no password and is not in `sudo`; sudoers narrowed to six commands. Support SSH key is opt-in via `SUPPORT_SSH_PUBKEY_FILE`. MediaMTX download is checksum-verified and bound to localhost. JSON built with `json.dumps`. Dispatcher/routing table no longer hardcode the iPhone subnet. `ENABLE_FUNNEL=0` keeps the app tailnet-only. |
| `*.service`, `streampi-update.timer` | Templated user/home. API now runs as `streampi`, not root. Updates every 6h (randomized), deferred while live. |
| `99-tether-routing` | New file: gateway/IP come from NetworkManager, so Android and iPhone tethers both work. |
| `stream-route.sh` | Deleted (unused, duplicated routing, appended to `rt_tables` on every run). |

## Tested here
API auth, lockout, injection, config/bitrate/SSID validation, PIN change/rotation (Flask test client);
`stream.sh` override/config injection and pipeline construction (stubbed GStreamer); tether dispatcher and
webhook block (stubs); shell syntax; UI JavaScript parses.

## NOT tested, please try on one real unit first
- Running the API as `streampi` (sudo, `journalctl`, `vcgencmd`, `nmcli`, Tailscale CLI access)
- Funnel/`serve` forwarding: check the cookie login works over the public URL (the `Secure` flag is only set
  when `X-Forwarded-Proto: https` is present)
- `checksums.sha256` exists for the pinned MediaMTX release
- Audio auto-detect with your real mics, and `latency`/bitrate behaviour end to end
- Rollback path in `update.sh`

## Rolling out to devices already in the field
Old devices run the OLD `update.sh`, which uses the token you are about to revoke, only copies a fixed file list,
and never replaces itself. They will stop updating once the token is revoked. Plan on running the new
`update.sh` once per device by hand (over Tailscale SSH), with `REPO_URL`/`BRANCH` in `/etc/streampi/update.conf`
if needed. Existing customers also keep their current PIN (a `0000` default shows a "change your PIN" prompt at
login), their `streampi` password and your SSH key until you decide how to retire them.

## Next pass
`routing-manager.sh` (route flapping every 3s), real camera thumbnails instead of the test pattern, wiring
monitors to push notifications, and a README.
