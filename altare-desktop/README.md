# Helo Desktop — Chrome + v2rayN in your browser

A lightweight Linux desktop (Xvfb + Openbox) with **original Google Chrome**,
served through noVNC. Built for Altare
App Hosting from GitHub (no Dockerfile): `install.sh` downloads .debs and
the official Chrome build and extracts it under `vendor/`
(no root needed); `start.sh` runs the desktop and serves noVNC on `$PORT`.

Right-click the desktop for the menu: Google Chrome, Terminal. Chrome
autostarts.

## Docker image (recommended for Altare Docker Apps)

Prebuilt image, published by GitHub Actions from `Dockerfile` in this
folder:

```
ghcr.io/26-gitapp/helo-desktop:latest
```

Altare console: **Apps → New app → Docker image**, then set:

| Field | Value |
|---|---|
| Image | `ghcr.io/26-gitapp/helo-desktop:latest` |
| Private registry | OFF (public image) |
| Port | `6080` |
| Data folder | `/home/desktop` |
| Size | at least 2 GB RAM (4 GB recommended), 1+ CPU |

Environment variables:

| Variable | Value |
|---|---|
| `DESKTOP_PASSWORD` | **required** — a strong password you choose; the container refuses to start without it |
| `TZ` | `America/Los_Angeles` |
| `DESKTOP_VIEW_PASSWORD` | optional — view-only password (see below) |
| `API_TOKEN` | optional — enables the REST API (see below) |

Open the app's `https://<name>.go.altare.global` address, click
**Connect**, and enter `DESKTOP_PASSWORD` (VNC uses the first
8 characters). Local test:

```bash
docker build -t helo-desktop altare-desktop
docker run --rm -p 6080:6080 -e DESKTOP_PASSWORD=<your-password> helo-desktop
# open http://localhost:6080/vnc.html
```

## Altare console settings (exact)

Create the app: **Apps → New app → GitHub repository** →
`26-gitapp/Heloagent`, then set:

| Field | Value |
|---|---|
| Root directory | `altare-desktop` |
| Runtime | Python (any 3.x) |
| Install command | `pip install -r requirements.txt && bash install.sh` |
| Build command | *(leave empty)* |
| Start command | `bash start.sh` |
| Size | at least 2 GB RAM (4 GB recommended), 1+ CPU |

Environment variables (**Settings → Variables**):

| Variable | Value |
|---|---|
| `DESKTOP_PASSWORD` | **required** — a strong password you choose; the desktop refuses to start without it |
| `TZ` | `America/Los_Angeles` |
| `DESKTOP_VIEW_PASSWORD` | optional — view-only password (see below), same as the Docker image |
| `API_TOKEN` | optional — enables the REST API (see "REST API" below), same as the Docker image |

`PORT` is set by Altare automatically. Open the app's
`https://<name>.go.altare.global` address, click **Connect**, and enter
`DESKTOP_PASSWORD`. Note: VNC authentication uses only the first
8 characters of the password.

This path now runs the same desktop (taskbar, desktop icons, Chrome-CDP
audio capture) and the same REST API as the Docker image, with one exception:
**v2rayN is Docker-image only** here — `install.sh` on this path only
fetches Chrome, so `/v1/apps/launch {"app":"v2rayn"}` correctly
answers 404 "not installed on this deployment" instead of a raw error.
Use the Docker image if you need v2rayN.

## Multi-user viewing (view-only)

Several people can connect at the same time to the same screen
(x11vnc `-shared`). `DESKTOP_PASSWORD` gives full control;
set `DESKTOP_VIEW_PASSWORD` to a different password for view-only
watchers: they enter it at the same Connect prompt and can watch
live — including while an agent works through the API — but their
mouse/keyboard input is ignored. Both passwords use only their
first 8 characters (VNC limit), so make the first 8 differ.
Taskbar: left-click a task to restore/minimize, right-click closes it.

## Security

- The desktop is reachable from the public internet at the app URL.
  The only gate is `DESKTOP_PASSWORD` — use a long random one and never
  commit it to this repo (it is read from the environment only).
- Anyone who logs in controls the whole desktop, including a terminal.
  Do not sign in to sensitive accounts unless you accept that risk.
- Chrome runs with `--no-sandbox` (required in this container setup).

## Limitations

- Install downloads ~600 MB–1 GB (Chrome, .deb closure — now also
  including pcmanfm, tint2, wmctrl/xdotool/scrot/xclip/tesseract/ffmpeg
  so the taskbar, desktop icons, audio, and REST API all work on this path
  too) and `vendor/` is roughly 1.5–2.5 GB on disk. First deploy/build can take
  several minutes; if Altare's build step times out, re-deploy —
  `install.sh` is idempotent and skips finished downloads within the
  same filesystem, but a fresh build container starts over.
- `/dev/shm` in app containers is often small; Chrome is launched with
  `--disable-dev-shm-usage` to cope, at some performance cost.
- No audible sound in noVNC; Chrome output goes to a virtual sink
  capturable via the API (Docker image). Clipboard is best-effort.
- Files live in `vendor/home/` inside the app filesystem; they may not
  survive redeploys unless Altare keeps the app disk.
- Persian/Arabic fonts: Noto core + DejaVu + Liberation are installed.

## Local test

```bash
bash install.sh
DESKTOP_PASSWORD=choose-one PORT=6080 bash start.sh
# open http://localhost:6080/vnc.html
```

## REST API (agent control)

Same HTTPS address, path `/v1/*`. Set env `API_TOKEN` (strong random,
never commit it) to enable; unset = API disabled. Optional
`API_TOKEN_EXPIRES` (unix timestamp). Rotate/revoke instantly by changing
`API_TOKEN` in Altare and redeploying. No Tailscale.
Auth accepts either header — `Authorization: Bearer <token>` or
`X-API-Token: <token>` — same token, same constant-time check; never put
the token in a URL/query string.
If your hosting edge strips both of those headers before they reach the
container (seen on some Altare/Pelican-based deployments — check with
`GET /v1/health`, whose `received_header_names` lists exactly what this
script received), use the cookie bootstrap instead: `POST
/v1/auth/session {"token":"..."}` once, body only, which returns a signed
session cookie every other endpoint also accepts. The real token still
never appears in a URL or in any log either way.

```bash
BASE=https://<name>.go.altare.global
curl $BASE/v1/health
curl -H "Authorization: Bearer $API_TOKEN" $BASE/v1/status
curl -H "X-API-Token: $API_TOKEN" $BASE/v1/status   # equivalent header
# If headers get stripped by the proxy, use the cookie instead:
curl -c cookies.txt -X POST -H 'Content-Type: application/json' \
  -d "{\"token\":\"$API_TOKEN\"}" $BASE/v1/auth/session
curl -b cookies.txt $BASE/v1/status
curl -H "Authorization: Bearer $API_TOKEN" $BASE/v1/openapi.json
curl -X POST -H "Authorization: Bearer $API_TOKEN" \
  -H 'Content-Type: application/json' \
  -d '{"action":"goto","url":"https://example.com"}' $BASE/v1/browser
curl -X POST -H "Authorization: Bearer $API_TOKEN" \
  -d '{"cmd":"ls ~"}' $BASE/v1/exec
```

Endpoints: status, screenshot, OCR, windows/focus, input
(click/move/scroll/key/type), clipboard, apps launch/close, processes/kill,
browser tabs/goto/back/forward/reload/text/accessibility/click/fill,
files list/search/read/write/create/upload/download/copy/move/delete,
exec, settings, restart-desktop, logs. Destructive actions need
`"confirm":true`. Responses: `{request_id, ok, result|error}`.
`Idempotency-Key` header supported on POST. Full contract:
`GET /v1/openapi.json` (auth required).

Security: the token gives full desktop control incl. command execution —
treat it like a password, give it only to a trusted agent, never put it in
a URL or commit it. Logs keep only time/type/result/code.
Hardening: the op log also expires entries after 1h (on top of its 200-entry
cap); `/v1/files/read|download|copy` refuse Chromium credential/cookie
stores (`Cookies`, `Login Data`, `Web Data`, …) even though they live under
`$HOME`, so stored browser passwords/cookies/login tokens can never be
extracted through the API; and any `/v1/exec` command containing `sudo`
additionally requires `"confirm":true`, so admin-privileged commands need a
separate explicit confirmation from whoever holds the token.
Network model: this API rides the same public Altare HTTPS domain as noVNC
(no Tailscale) — the only gate is the Bearer token (plus HTTPS from
Altare's edge). There is no separate private/VPN-only network path; if you
need the API reachable only over a private tailnet instead of the public
Altare URL, that needs a different hosting setup (a box you run yourself
with Tailscale installed), not this Altare-hosted image.
Unsupported in container: camera, microphone, OS restart/shutdown.
Audio capture has no system audio server at all (every Unix-socket audio
daemon tried — PipeWire, then plain PulseAudio — got its connection
accepted then killed right at the peer-credential/auth step on this
host's sandbox, a platform-level restriction no in-container config
could work around). Instead, `POST /v1/audio/record` {"seconds":10}
captures audio directly from a Chrome tab's own `<audio>`/`<video>`
elements via the DevTools Protocol (`captureStream` + `MediaRecorder`,
no browser extension needed) and returns mp3 base64, transcoded with
ffmpeg from the recorded webm/opus (max 120s; nothing stored). This only
hears tab media elements, not arbitrary desktop/system output the old
null sink would have mixed in. `GET /v1/audio/status` reports whether
Chrome's DevTools Protocol is reachable and how many media elements each
open tab currently has — there is no sink/server to report anymore.
The `desktop` user has passwordless
sudo baked in at build time (so v2rayN TUN's sudo prompt would accept it
where sudo actually works). On a plain `docker run` (real root available),
`docker-entrypoint.sh` also syncs the Linux account password to
`DESKTOP_PASSWORD` at startup. **On Altare** the container runs as uid 1001
with `no_new_privileges`, so sudo/root is unavailable at runtime regardless
of the sudoers file — v2rayN TUN cannot work there (use SOCKS/system-proxy
mode) and the Linux account password sync is a no-op; this is harmless
because nothing remote ever logs into that account — the only gates
reachable from outside are the VNC password and the API Bearer token, and
anyone holding either effectively controls the whole desktop, so protect
both. Desktop has a tint2 taskbar (minimized windows restore from it)
and icons launch directly.

Idle connections: keepalive is on (x11vnc `-ping 15`, websockify
heartbeat when supported, TCP keepalive in the API proxy, no idle
timeout), so an idle noVNC session should stay connected. If it still
drops after a long idle, that is the hosting platform's proxy timeout —
reconnecting restores the same desktop session, nothing is lost.
Taskbar: left-click a task button to restore/minimize (including
minimized windows), right-click to close the window. v2rayN normally
only hides to tray on close; here closing its window exits it
(relaunch from its icon).

## Altare runtime limits (verified from logs)
Altare runs this image as uid 1001 with `no_new_privileges`: sudo/root is
impossible at runtime, so **v2rayN TUN mode cannot work on Altare** (it needs
root). Use v2rayN SOCKS/system-proxy mode instead. Audio has no system
server at all anymore — it captures per-tab via Chrome's DevTools
Protocol instead (see the audio note above for why).


## Taskbar / audio notes (2026-12-23)
- Chrome's profile lives at `~/.config/google-chrome-cdp`, not the OS
  default `~/.config/google-chrome`. Since Chrome 136, `--remote-debugging-port`
  is silently ignored whenever it targets Chrome's recognized *default*
  data directory — a deliberate security change (prevents malware reading
  real cookies over an unauthenticated localhost port), not reversible by
  any flag. Our directory used to be exactly that default path, so the API
  (CDP), `/v1/audio/record`, and every `/v1/browser/*` endpoint silently
  never worked. Renaming the profile directory is the fix; it does mean a
  fresh Chrome profile (no migration of whatever was in the old path).
- Taskbar is tint2 with `panel_items = TC` (taskbar+clock, no launcher,
  no task icons): launcher/icon-cache paths segfault tint2 on Altare.
  Launch apps from desktop icons. Left-click task = restore/minimize,
  right-click task = close window.
- Audio has no background daemon at all now. Two system audio servers
  were tried and both hit the same wall on Altare's sandbox — the
  connection gets accepted then killed right at the peer-credential/auth
  step ("Connection terminated"), even from our own private, same-user
  D-Bus session bus — which looks like a platform-level restriction on
  Unix-socket peer credentials (SO_PEERCRED/SCM_CREDENTIALS), not
  something fixable from inside the container. `POST /v1/audio/record`
  now captures on demand straight from a Chrome tab's own media elements
  via the DevTools Protocol instead, sidestepping system audio servers
  (and their Unix sockets) entirely.
- Supervisor caps restarts (6) and logs once instead of looping.
