#!/usr/bin/env bash
# Helo Desktop entrypoint: Xvfb + Openbox + pcmanfm desktop icons + x11vnc + noVNC.
# Requires DESKTOP_PASSWORD in the environment. No default password.
set -uo pipefail

if [ -z "${DESKTOP_PASSWORD:-}" ]; then
  echo "[desktop] ERROR: DESKTOP_PASSWORD env var is required (no default)." >&2
  echo "[desktop] Set it in Altare: Docker app -> Variables." >&2
  exit 1
fi

# Best-effort: sync the Linux "desktop" account password to DESKTOP_PASSWORD.
# The image bakes a placeholder password at build time (Dockerfile) because
# only the runtime value is known. This only succeeds where sudo/root is
# actually usable (e.g. a plain `docker run`); on Altare the container runs
# as uid 1001 with no_new_privileges, so sudo is unavailable and this is a
# harmless no-op there. Either way nothing remote reaches this account: the
# only exposed gates are the VNC password and the API Bearer token below.
echo "desktop:$DESKTOP_PASSWORD" | sudo -n chpasswd 2>/dev/null \
  && echo "[desktop] Linux account password synced to DESKTOP_PASSWORD" \
  || echo "[desktop] NOTE: no sudo at runtime (expected on Altare); Linux account password stays at its build-time placeholder (irrelevant: nothing remote logs into it)"

PORT="${PORT:-6080}"
export TZ="${TZ:-America/Los_Angeles}"
export HOME="${HOME:-/home/desktop}"
export DISPLAY=":99"
mkdir -p "$HOME/Desktop" "$HOME/.config/openbox" "$HOME/.config/pcmanfm/default" \
  "$HOME/.config/libfm" "$HOME/.local/bin" "$HOME/.local/share"
# Fresh private runtime dir every start: a stale /tmp/xdg-runtime from a
# previous container/user can break things that rely on it.
XDG_RUNTIME_DIR="$(mktemp -d /tmp/xdg-runtime.XXXXXX)"
chmod 700 "$XDG_RUNTIME_DIR"
export XDG_RUNTIME_DIR
# NOTE: Altare runs this image as uid 1001 with no_new_privileges, so
# sudo/root is impossible at runtime ("/etc/sudo.conf owned by uid 1001",
# "no new privileges flag prevents sudo"). v2rayN TUN mode therefore
# cannot work on Altare; use system-proxy / SOCKS mode instead.
echo "[desktop] NOTE: no root/sudo on Altare (no_new_privileges); v2rayN TUN unavailable, use SOCKS/system proxy"
# Purge stale icon-theme caches from the persistent home.
rm -rf "$HOME/.cache/icon-theme.cache" "$HOME/.cache/gtk-3.0" \
  "$HOME/.icons/.icon-theme.cache" 2>/dev/null || true
find "$HOME/.cache" -maxdepth 2 -name '*icon*cache*' -delete 2>/dev/null || true
echo "[desktop] uid=$(id -u) home=$(ls -ld "$HOME" 2>/dev/null | awk '{print $1, $3}') shm=$(df -h /dev/shm 2>/dev/null | awk 'NR==2{print $4}') runtime=$XDG_RUNTIME_DIR"

# --- Launchers -------------------------------------------------------------
# Chrome: persistent profile in the data folder; clear stale singleton locks
# so it always relaunches after being closed.
cat > "$HOME/.local/bin/google-chrome" <<'EOF'
#!/bin/sh
PROFILE="$HOME/.config/google-chrome-cdp"
mkdir -p "$PROFILE"
if ! pgrep -f -- "--user-data-dir=$PROFILE" >/dev/null 2>&1; then
  rm -f "$PROFILE/SingletonLock" "$PROFILE/SingletonSocket" "$PROFILE/SingletonCookie" \
        "$PROFILE/DevToolsActivePort"
fi
exec /usr/bin/google-chrome --no-sandbox --disable-dev-shm-usage \
  --disable-gpu --no-first-run --remote-debugging-port=9222 \
  --remote-debugging-address=127.0.0.1 --user-data-dir="$PROFILE" "$@"
EOF

# v2rayN: run from a writable copy in the persistent home so configs
# (guiConfigs) survive redeploys; refresh the copy when the image version changes.
cat > "$HOME/.local/bin/v2rayn" <<'EOF'
#!/bin/sh
APP="$HOME/.local/share/v2rayN-app"
STAMP="$APP/.image-version"
WANT="${V2RAYN_VERSION:-unknown}"
if [ ! -x "$APP/v2rayN" ] || [ "$(cat "$STAMP" 2>/dev/null)" != "$WANT" ]; then
  echo "[v2rayN] preparing $WANT in $APP (first run copies ~300MB)..."
  if [ -d "$APP/guiConfigs" ]; then
    mv "$APP/guiConfigs" /tmp/v2rayn-guiConfigs-backup
  fi
  rm -rf "$APP"
  mkdir -p "$APP"
  cp -a /opt/v2rayN/. "$APP/"
  if [ -d /tmp/v2rayn-guiConfigs-backup ]; then
    rm -rf "$APP/guiConfigs"
    mv /tmp/v2rayn-guiConfigs-backup "$APP/guiConfigs"
  fi
  echo "$WANT" > "$STAMP"
fi
cd "$APP" || exit 1
# v2rayN intercepts window-close and only minimizes/hides (no tray here,
# so right-click-close on the taskbar never exits it). Force
# Hide2TrayWhenClose=true so close hides the window, then the watcher
# below notices the window left the taskbar and exits the process.
# Normal minimize keeps the window in the taskbar list, so it is safe.
mkdir -p "$APP/guiConfigs"
python3 - "$APP/guiConfigs/guiNConfig.json" <<'PYEOF'
import json, os, sys
path = sys.argv[1]
try:
    with open(path) as f: cfg = json.load(f)
    if not isinstance(cfg, dict): cfg = {}
except Exception:
    cfg = {}
ui = cfg.get("UiItem")
if not isinstance(ui, dict): ui = cfg["UiItem"] = {}
ui["Hide2TrayWhenClose"] = True
ui["AutoHideStartup"] = False
tmp = path + ".tmp"
with open(tmp, "w") as f: json.dump(cfg, f, indent=2)
os.replace(tmp, path)
PYEOF
"$APP/v2rayN" "$@" &
PID=$!
seen=0; missing=0
while kill -0 "$PID" 2>/dev/null; do
  if wmctrl -lp 2>/dev/null | awk -v p="$PID" '$3==p{f=1} END{exit !f}'; then
    seen=1; missing=0
  elif [ "$seen" = 1 ]; then
    missing=$((missing+1))
    if [ "$missing" -ge 3 ]; then
      echo "[v2rayN] window closed, exiting"
      kill -TERM "$PID" 2>/dev/null
      sleep 2
      kill -KILL "$PID" 2>/dev/null
      break
    fi
  fi
  sleep 1
done
wait "$PID" 2>/dev/null
exit $?
EOF
chmod +x "$HOME/.local/bin/google-chrome" "$HOME/.local/bin/v2rayn"
export PATH="$HOME/.local/bin:$PATH"

# --- Desktop icons (.desktop files shown by pcmanfm --desktop) --------------
make_icon() { # file name exec icon categories
  cat > "$HOME/Desktop/$1.desktop" <<EOF
[Desktop Entry]
Type=Application
Name=$2
Exec=$3
Icon=$4
Terminal=false
Categories=$5
EOF
  chmod +x "$HOME/Desktop/$1.desktop"
}
CHROME_ICON=/opt/google/chrome/product_logo_128.png
[ -f "$CHROME_ICON" ] || CHROME_ICON=google-chrome
PCMANFM_ICON=/usr/share/icons/hicolor/48x48/apps/system-file-manager.png
[ -f "$PCMANFM_ICON" ] || PCMANFM_ICON=/usr/share/icons/hicolor/48x48/places/folder.png
[ -f "$PCMANFM_ICON" ] || PCMANFM_ICON="$CHROME_ICON"
XTERM_ICON=/usr/share/icons/hicolor/48x48/apps/xterm-color.png
[ -f "$XTERM_ICON" ] || XTERM_ICON=utilities-terminal
make_icon google-chrome "Google Chrome" "$HOME/.local/bin/google-chrome" \
  "$CHROME_ICON" "Network;WebBrowser;"
make_icon v2rayn "v2rayN" "$HOME/.local/bin/v2rayn" \
  "/opt/v2rayN/v2rayN.png" "Network;"
make_icon pcmanfm "Files" "pcmanfm $HOME" \
  "$PCMANFM_ICON" "System;FileManager;"
make_icon xterm "Terminal" "xterm" \
  "$XTERM_ICON" "System;TerminalEmulator;"

# pcmanfm desktop: double-click to open, dark background, icons visible.
# quick_exec=1: launch desktop icons directly, no "executable script" prompt.
cat > "$HOME/.config/libfm/libfm.conf" <<'EOF'
[config]
single_click=0
quick_exec=1
EOF
cat > "$HOME/.config/pcmanfm/default/desktop-items-0.conf" <<'EOF'
[*]
wallpaper_mode=color
wallpaper_common=1
desktop_bg=#1e3a5f
desktop_fg=#ffffff
desktop_shadow=#000000
show_wm_menu=1
sort=mtime;ascending;
show_documents=0
show_trash=0
show_mounts=0
EOF
cat > "$HOME/.config/pcmanfm/default/pcmanfm.conf" <<'EOF'
[config]
bm_open_method=0
[volume]
mount_on_startup=0
mount_removable=0
autorun=0
[ui]
always_show_tabs=0
max_tab_chars=32
win_width=900
win_height=600
EOF

# --- Openbox right-click menu ----------------------------------------------
cat > "$HOME/.config/openbox/menu.xml" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<openbox_menu xmlns="http://openbox.org/3.4/menu">
  <menu id="root-menu" label="Desktop">
    <item label="Google Chrome"><action name="Execute"><command>$HOME/.local/bin/google-chrome</command></action></item>
    <item label="v2rayN"><action name="Execute"><command>$HOME/.local/bin/v2rayn</command></action></item>
    <item label="Files"><action name="Execute"><command>pcmanfm $HOME</command></action></item>
    <item label="Terminal"><action name="Execute"><command>xterm</command></action></item>
  </menu>
</openbox_menu>
EOF

mkdir -p "$HOME/.config/tint2"
# Shipped config wins over any stale copy in the persistent data folder.
cp /usr/local/share/helo/tint2rc "$HOME/.config/tint2/tint2rc"

PIDS=()
cleanup() { kill "${PIDS[@]}" 2>/dev/null || true; }
trap cleanup EXIT INT TERM

start_xvfb() {
  Xvfb :99 -screen 0 1280x800x24 +extension RANDR -nolisten tcp &
  PIDS+=($!)
}
start_chrome() {
  # Logged (not /dev/null) and supervised: a silent crash here used to
  # mean CDP (127.0.0.1:9222) and therefore /v1/audio/record, /v1/browser/*
  # etc. went dead with zero visibility and nothing ever restarted it.
  : > /tmp/chrome.log
  "$HOME/.local/bin/google-chrome" about:blank >>/tmp/chrome.log 2>&1 &
  PIDS+=($!)
}
start_openbox() { openbox & PIDS+=($!); }
start_desktop_icons() { pcmanfm --desktop >/dev/null 2>&1 & PIDS+=($!); }
start_taskbar() { tint2 >>/tmp/tint2.log 2>&1 & PIDS+=($!); }
start_x11vnc() {
  # Multi-user: -shared lets several viewers connect at once to the same
  # screen. DESKTOP_PASSWORD = full control; optional
  # DESKTOP_VIEW_PASSWORD = view-only (watch, no input) via x11vnc
  # -passwdfile with __BEGIN_VIEWONLY__ marker; rm: deletes file after read.
  umask 077
  if [ -n "${DESKTOP_VIEW_PASSWORD:-}" ]; then
    printf '%s\n__BEGIN_VIEWONLY__\n%s\n' "$DESKTOP_PASSWORD" "$DESKTOP_VIEW_PASSWORD" > /tmp/vncpass
  else
    printf '%s\n' "$DESKTOP_PASSWORD" > /tmp/vncpass
  fi
  chmod 600 /tmp/vncpass
  # -ping 15: 1x1 framebuffer update every 15s keeps idle connections alive.
  x11vnc -display :99 -passwdfile rm:/tmp/vncpass -localhost -forever \
    -shared -noxdamage -ping 15 -quiet &
  PIDS+=($!)
}

echo "[desktop] Xvfb :99 1280x800"
start_xvfb
sleep 2
if command -v dbus-daemon >/dev/null 2>&1; then
  DBUS_SESSION_BUS_ADDRESS="$(dbus-daemon --session --fork --print-address 2>/dev/null || true)"
  [ -n "$DBUS_SESSION_BUS_ADDRESS" ] && export DBUS_SESSION_BUS_ADDRESS
fi
echo "[desktop] Openbox + desktop icons (pcmanfm)"
start_openbox
sleep 1
start_desktop_icons
start_taskbar
echo "[desktop] x11vnc localhost:5900 (password auth)"
start_x11vnc
sleep 1
echo "[desktop] Google Chrome"
start_chrome
for i in $(seq 1 15); do
  [ -s "$HOME/.config/google-chrome-cdp/DevToolsActivePort" ] && break
  sleep 1
done
if [ ! -s "$HOME/.config/google-chrome-cdp/DevToolsActivePort" ]; then
  # One single, serialized recovery: this is NOT a retry loop (a
  # periodic "restart on CDP failure" supervisor entry used to call
  # start_chrome() repeatedly, which stacked up to 7 chrome processes
  # all fighting over the same profile lock with "Profile error" windows,
  # since CDP never came up for any of them -- killing every matching
  # process and clearing every lock ourselves, once, then trying exactly
  # once more, is the safe way to recover from that contention).
  echo "[desktop] Chrome's DevToolsActivePort never appeared; clearing locks and retrying once" >&2
  tail -n 40 /tmp/chrome.log 2>/dev/null | sed 's/^/[chrome] /' >&2
  pkill -f -- "--user-data-dir=$HOME/.config/google-chrome-cdp" 2>/dev/null || true
  sleep 2
  rm -f "$HOME/.config/google-chrome-cdp/SingletonLock" \
        "$HOME/.config/google-chrome-cdp/SingletonSocket" \
        "$HOME/.config/google-chrome-cdp/SingletonCookie" \
        "$HOME/.config/google-chrome-cdp/DevToolsActivePort"
  start_chrome
  for i in $(seq 1 15); do
    [ -s "$HOME/.config/google-chrome-cdp/DevToolsActivePort" ] && break
    sleep 1
  done
  if [ ! -s "$HOME/.config/google-chrome-cdp/DevToolsActivePort" ]; then
    echo "[desktop] WARNING: Chrome's CDP still not up after one clean retry; chrome.log tail:" >&2
    tail -n 40 /tmp/chrome.log 2>/dev/null | sed 's/^/[chrome] /' >&2
  fi
fi

echo "[desktop] noVNC upstream 127.0.0.1:6081, API+proxy on 0.0.0.0:$PORT"
WS_OPTS=""
websockify --help 2>&1 | grep -q -- '--heartbeat' && WS_OPTS="--heartbeat=25"
# shellcheck disable=SC2086
websockify $WS_OPTS --web /usr/share/novnc 127.0.0.1:6081 localhost:5900 &
WS_PID=$!
PIDS+=($WS_PID)
sleep 1
PORT="$PORT" python3 /usr/local/bin/helo-api.py &
API_PID=$!
PIDS+=($API_PID)

# Supervision: restart desktop pieces if they die, with exponential
# backoff (5s -> 60s cap) so a crashing piece cannot flood the logs.
# Exit if websockify or the API dies.
declare -A RESTART_AT=() RESTART_DELAY=() FAIL_COUNT=() GAVE_UP=()
supervise() { # name check-command start-function
  local name="$1" check="$2" starter="$3" now delay
  if eval "$check" >/dev/null 2>&1; then
    RESTART_DELAY[$name]=5; FAIL_COUNT[$name]=0
    return 0
  fi
  if [ "${GAVE_UP[$name]:-0}" = 1 ]; then return 0; fi
  now=$(date +%s)
  if [ "$now" -lt "${RESTART_AT[$name]:-0}" ]; then
    return 0
  fi
  FAIL_COUNT[$name]=$(( ${FAIL_COUNT[$name]:-0} + 1 ))
  if [ "${FAIL_COUNT[$name]}" -gt 6 ]; then
    echo "[desktop] $name keeps dying; giving up (logged once, no restart loop)"
    GAVE_UP[$name]=1
    return 0
  fi
  delay="${RESTART_DELAY[$name]:-5}"
  echo "[desktop] $name died, restarting (backoff ${delay}s)"
  case "$name" in
    tint2) tail -n 5 /tmp/tint2.log 2>/dev/null | sed 's/^/[tint2] /' ;;
  esac
  "$starter"
  RESTART_AT[$name]=$((now + delay))
  delay=$((delay * 2)); [ "$delay" -gt 60 ] && delay=60
  RESTART_DELAY[$name]=$delay
}
while kill -0 "$WS_PID" 2>/dev/null && kill -0 "$API_PID" 2>/dev/null; do
  sleep 5
  if ! pgrep -x Xvfb >/dev/null; then
    echo "[desktop] Xvfb died, restarting stack"
    start_xvfb; sleep 2; start_openbox; start_desktop_icons; start_taskbar; start_x11vnc
    # Chrome's X connection died with Xvfb; its own process may already be
    # gone or now orphaned on a dead display. Clear its locks (same as the
    # wrapper does when nothing is running) and start one fresh instance.
    pkill -f -- "--user-data-dir=$HOME/.config/google-chrome-cdp" 2>/dev/null || true
    rm -f "$HOME/.config/google-chrome-cdp/SingletonLock" \
          "$HOME/.config/google-chrome-cdp/SingletonSocket" \
          "$HOME/.config/google-chrome-cdp/SingletonCookie" \
          "$HOME/.config/google-chrome-cdp/DevToolsActivePort"
    start_chrome
  fi
  supervise Openbox 'pgrep -x openbox' start_openbox
  supervise pcmanfm 'pgrep -x pcmanfm' start_desktop_icons
  supervise tint2 'pgrep -x tint2' start_taskbar
  supervise x11vnc 'pgrep -x x11vnc' start_x11vnc
done
echo "[desktop] websockify/API exited" >&2
exit 1
