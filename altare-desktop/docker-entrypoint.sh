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
  "$HOME/.config/libfm" "$HOME/.local/bin" "$HOME/.local/share" /tmp/xdg-runtime
chmod 700 /tmp/xdg-runtime 2>/dev/null || true
export XDG_RUNTIME_DIR=/tmp/xdg-runtime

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
exec "$APP/v2rayN" "$@"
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
make_icon google-chrome "Google Chrome" "$HOME/.local/bin/google-chrome" \
  "google-chrome" "Network;WebBrowser;"
make_icon v2rayn "v2rayN" "$HOME/.local/bin/v2rayn" \
  "/opt/v2rayN/v2rayN.png" "Network;"
make_icon pcmanfm "Files" "pcmanfm $HOME" \
  "system-file-manager" "System;FileManager;"
make_icon xterm "Terminal" "xterm" \
  "utilities-terminal" "System;TerminalEmulator;"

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
cat > "$HOME/.config/tint2/tint2rc" <<EOF
panel_monitor = all
panel_position = bottom center horizontal
panel_size = 100% 40
panel_margin = 0 0
panel_padding = 6 4 6
panel_background_id = 1
panel_items = LTSBC
launcher_item_app = $HOME/Desktop/google-chrome.desktop
launcher_item_app = $HOME/Desktop/v2rayn.desktop
launcher_item_app = $HOME/Desktop/pcmanfm.desktop
launcher_item_app = $HOME/Desktop/xterm.desktop
launcher_icon_size = 28
taskbar_mode = single_desktop
taskbar_padding = 4 4 4
taskbar_background_id = 0
task_text = 1
task_icon = 1
task_maximum_size = 180 35
task_padding = 6 4
task_background_id = 2
task_active_background_id = 3
mouse_left = toggle_iconify
mouse_middle = none
mouse_right = close
mouse_scroll_up = toggle
mouse_scroll_down = iconify
systray_padding = 4 4 4
time1_format = %H:%M
clock_padding = 6 4
background_id = 1
rounded = 0
border_width = 0
background_color = #1a1a2e 100
background_id = 2
rounded = 4
border_width = 0
background_color = #2d4059 100
background_id = 3
rounded = 4
border_width = 0
background_color = #ea5455 100
EOF

PIDS=()
cleanup() { kill "${PIDS[@]}" 2>/dev/null || true; }
trap cleanup EXIT INT TERM

start_xvfb() {
  Xvfb :99 -screen 0 1280x800x24 +extension RANDR -nolisten tcp &
  PIDS+=($!)
}
start_openbox() { openbox & PIDS+=($!); }
start_desktop_icons() { pcmanfm --desktop >/dev/null 2>&1 & PIDS+=($!); }
start_taskbar() { tint2 >/dev/null 2>&1 & PIDS+=($!); }
start_audio() {
  # Virtual audio: PulseAudio null sink is the default output, so Chrome
  # plays into it and the API can record from its monitor source.
  pulseaudio --start --exit-idle-time=-1 >/dev/null 2>&1 || true
  for i in 1 2 3 4 5; do pactl info >/dev/null 2>&1 && break; sleep 1; done
  pactl list short sinks 2>/dev/null | grep -q '^[^[:space:]]*[[:space:]]helo[[:space:]]' \
    || pactl load-module module-null-sink sink_name=helo \
         sink_properties=device.description=Helo >/dev/null 2>&1 || true
  pactl set-default-sink helo >/dev/null 2>&1 || true
  pactl set-default-source helo.monitor >/dev/null 2>&1 || true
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
  x11vnc -display :99 -passwdfile rm:/tmp/vncpass -localhost -forever \
    -shared -noxdamage -quiet &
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
echo "[desktop] PulseAudio null sink (Chrome output capture via API)"
start_audio
echo "[desktop] Google Chrome"
"$HOME/.local/bin/google-chrome" about:blank >/dev/null 2>&1 &
PIDS+=($!)

echo "[desktop] noVNC upstream 127.0.0.1:6081, API+proxy on 0.0.0.0:$PORT"
websockify --web /usr/share/novnc 127.0.0.1:6081 localhost:5900 &
WS_PID=$!
PIDS+=($WS_PID)
sleep 1
PORT="$PORT" python3 /usr/local/bin/helo-api.py &
API_PID=$!
PIDS+=($API_PID)

# Supervision: restart desktop pieces if they die, exit if websockify dies.
while kill -0 "$WS_PID" 2>/dev/null && kill -0 "$API_PID" 2>/dev/null; do
  sleep 5
  pgrep -x Xvfb >/dev/null || { echo "[desktop] Xvfb died, restarting"; start_xvfb; sleep 2; start_openbox; start_desktop_icons; start_taskbar; start_x11vnc; }
  pgrep -x openbox >/dev/null || { echo "[desktop] Openbox died, restarting"; start_openbox; }
  pgrep -x pcmanfm >/dev/null || { echo "[desktop] pcmanfm died, restarting"; start_desktop_icons; }
  pgrep -x tint2 >/dev/null || { echo "[desktop] tint2 died, restarting"; start_taskbar; }
  pactl info >/dev/null 2>&1 || { echo "[desktop] PulseAudio died, restarting"; start_audio; }
  pgrep -x x11vnc >/dev/null || { echo "[desktop] x11vnc died, restarting"; start_x11vnc; }
done
echo "[desktop] websockify exited" >&2
exit 1
