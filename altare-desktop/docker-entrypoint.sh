#!/usr/bin/env bash
# Helo Desktop entrypoint: Xvfb + Openbox + pcmanfm desktop icons + x11vnc + noVNC.
# Requires DESKTOP_PASSWORD in the environment. No default password.
set -uo pipefail

if [ -z "${DESKTOP_PASSWORD:-}" ]; then
  echo "[desktop] ERROR: DESKTOP_PASSWORD env var is required (no default)." >&2
  echo "[desktop] Set it in Altare: Docker app -> Variables." >&2
  exit 1
fi

PORT="${PORT:-6080}"
export TZ="${TZ:-America/Los_Angeles}"
export HOME="${HOME:-/home/desktop}"
export DISPLAY=":99"
mkdir -p "$HOME/Desktop" "$HOME/.config/openbox" "$HOME/.config/pcmanfm/default" \
  "$HOME/.config/libfm" "$HOME/.local/bin" "$HOME/.local/share"
# Fresh private runtime dir every start: a stale /tmp/xdg-runtime from a
# previous container/user breaks PulseAudio and D-Bus on Altare.
XDG_RUNTIME_DIR="$(mktemp -d /tmp/xdg-runtime.XXXXXX)"
chmod 700 "$XDG_RUNTIME_DIR"
export XDG_RUNTIME_DIR
mkdir -p "$XDG_RUNTIME_DIR/pulse"
chmod 700 "$XDG_RUNTIME_DIR/pulse"
export PULSE_SERVER="unix:$XDG_RUNTIME_DIR/pulse/native"
export PULSE_COOKIE="$XDG_RUNTIME_DIR/pulse/cookie"
# v2rayN TUN mode asks for a sudo password in the GUI despite passwordless
# sudo. Give the desktop user a real password = DESKTOP_PASSWORD so that
# prompt (and pkexec/polkit) accepts the same password as the desktop.
# chpasswd goes through PAM and silently rejects weak passwords, which
# left the TUN sudo prompt rejecting the desktop password. Set the hash
# directly with usermod (bypasses PAM quality checks), log result, and
# verify the shadow hash actually matches DESKTOP_PASSWORD.
if HASH="$(openssl passwd -6 "$DESKTOP_PASSWORD" 2>/dev/null)" && \
   sudo -n usermod -p "$HASH" desktop 2>/tmp/usermod.log; then
  if sudo -n python3 -c '
import crypt, os, subprocess, sys
shadow = subprocess.check_output(["getent", "shadow", "desktop"]).decode().split(":")[1]
sys.exit(0 if crypt.crypt(os.environ["DESKTOP_PASSWORD"], shadow) == shadow else 1)
' 2>/dev/null; then
    echo "[desktop] sudo password set (= DESKTOP_PASSWORD, verified)"
  else
    echo "[desktop] WARNING: sudo password set but verification failed" >&2
  fi
else
  echo "[desktop] WARNING: could not set sudo password:" >&2
  tail -n 3 /tmp/usermod.log 2>/dev/null | sed 's/^/[usermod] /' >&2
fi
# Drop stale PulseAudio client/daemon config + cookie from the persistent
# home: an old client.conf/cookie pointing at a dead server makes pactl
# and Chrome fail with D-Bus/socket errors after redeploy.
rm -rf "$HOME/.config/pulse" "$HOME/.pulse"
# Purge stale icon-theme caches from the persistent home: tint2 segfaults
# loading a corrupt/stale icon theme cache after redeploy ("Loading icon
# theme cache..." then Segmentation fault on Altare).
rm -rf "$HOME/.cache/icon-theme.cache" "$HOME/.cache/gtk-3.0" \
  "$HOME/.icons/.icon-theme.cache" 2>/dev/null || true
find "$HOME/.cache" -maxdepth 2 -name '*icon*cache*' -delete 2>/dev/null || true
echo "[desktop] uid=$(id -u) home=$(ls -ld "$HOME" 2>/dev/null | awk '{print $1, $3}') shm=$(df -h /dev/shm 2>/dev/null | awk 'NR==2{print $4}') runtime=$XDG_RUNTIME_DIR"

# --- Launchers -------------------------------------------------------------
# Chrome: persistent profile in the data folder; clear stale singleton locks
# so it always relaunches after being closed.
cat > "$HOME/.local/bin/google-chrome" <<'EOF'
#!/bin/sh
PROFILE="$HOME/.config/google-chrome"
mkdir -p "$PROFILE"
if ! pgrep -f "google-chrome.*--user-data-dir=$PROFILE" >/dev/null 2>&1; then
  rm -f "$PROFILE/SingletonLock" "$PROFILE/SingletonSocket" "$PROFILE/SingletonCookie"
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
PCMANFM_ICON=/usr/share/icons/hicolor/48x48/apps/pcmanfm.png
[ -f "$PCMANFM_ICON" ] || PCMANFM_ICON=system-file-manager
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
start_openbox() { openbox & PIDS+=($!); }
start_desktop_icons() { pcmanfm --desktop >/dev/null 2>&1 & PIDS+=($!); }
start_taskbar() { tint2 >>/tmp/tint2.log 2>&1 & PIDS+=($!); }
start_audio() {
  # Virtual audio: PulseAudio null sink is the default output, so Chrome
  # plays into it and the API can record from its monitor source.
  # Minimal config only (stock config's udev/dbus modules kill the daemon
  # in the container). Foreground + supervised with backoff; log to file.
  mkdir -p "$XDG_RUNTIME_DIR/pulse"
  chmod 700 "$XDG_RUNTIME_DIR/pulse" 2>/dev/null || true
  rm -f "$XDG_RUNTIME_DIR/pulse/pid" "$XDG_RUNTIME_DIR/pulse/native"
  pulseaudio -n -F /usr/local/share/helo/pulse.pa \
    --exit-idle-time=-1 --disallow-exit --daemonize=no \
    --log-target=stderr >>/tmp/pulse.log 2>&1 &
  PIDS+=($!)
  for i in 1 2 3 4 5; do pactl info >/dev/null 2>&1 && break; sleep 1; done
}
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
  # Some apps also probe the system bus and log "Failed to connect to
  # system bus"; provide one if we can (passwordless sudo in container).
  if [ ! -S /run/dbus/system_bus_socket ]; then
    # PulseAudio probes the system bus; without the socket it logs
    # "Failed to connect to system bus" and dies on Altare. The earlier
    # attempt failed silently: dbus-daemon --system needs a machine-id
    # and /run/dbus owned by messagebus.
    sudo -n mkdir -p /run/dbus /var/lib/dbus 2>/dev/null
    sudo -n chown messagebus:messagebus /run/dbus 2>/dev/null
    sudo -n dbus-uuidgen --ensure=/var/lib/dbus/machine-id 2>/dev/null
    sudo -n dbus-daemon --system --fork 2>>/tmp/dbus-system.log || true
  fi
  if [ -S /run/dbus/system_bus_socket ]; then
    export DBUS_SYSTEM_BUS_ADDRESS="unix:path=/run/dbus/system_bus_socket"
    echo "[desktop] system D-Bus socket OK"
  else
    echo "[desktop] WARNING: system D-Bus socket missing; see /tmp/dbus-system.log" >&2
    tail -n 3 /tmp/dbus-system.log 2>/dev/null | sed 's/^/[dbus] /' >&2
  fi
fi
echo "[desktop] Openbox + desktop icons (pcmanfm)"
start_openbox
sleep 1
start_desktop_icons
start_taskbar
echo "[desktop] x11vnc localhost:5900 (password auth)"
start_x11vnc
sleep 1
echo "[desktop] PulseAudio null sink (Chrome output capture via API)"
start_audio
echo "[desktop] Google Chrome"
"$HOME/.local/bin/google-chrome" about:blank >/dev/null 2>&1 &
PIDS+=($!)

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
declare -A RESTART_AT=() RESTART_DELAY=()
supervise() { # name check-command start-function
  local name="$1" check="$2" starter="$3" now delay
  if eval "$check" >/dev/null 2>&1; then
    RESTART_DELAY[$name]=5
    return 0
  fi
  now=$(date +%s)
  if [ "$now" -lt "${RESTART_AT[$name]:-0}" ]; then
    return 0
  fi
  delay="${RESTART_DELAY[$name]:-5}"
  echo "[desktop] $name died, restarting (backoff ${delay}s)"
  case "$name" in
    tint2) tail -n 5 /tmp/tint2.log 2>/dev/null | sed 's/^/[tint2] /' ;;
    PulseAudio) tail -n 5 /tmp/pulse.log 2>/dev/null | sed 's/^/[pulse] /' ;;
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
  fi
  supervise Openbox 'pgrep -x openbox' start_openbox
  supervise pcmanfm 'pgrep -x pcmanfm' start_desktop_icons
  supervise tint2 'pgrep -x tint2' start_taskbar
  supervise PulseAudio 'pactl info' start_audio
  supervise x11vnc 'pgrep -x x11vnc' start_x11vnc
done
echo "[desktop] websockify/API exited" >&2
exit 1
