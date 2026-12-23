#!/usr/bin/env bash
# Altare desktop runtime (GitHub-repo / Python-runtime path, no Dockerfile):
# Xvfb + Openbox + pcmanfm desktop icons + tint2 taskbar + x11vnc + noVNC +
# Chrome-CDP audio capture + the REST API on $PORT. Mirrors docker-entrypoint.sh so
# this path and the Docker image behave the same way.
# Requires DESKTOP_PASSWORD in the environment. No default password.
set -uo pipefail
cd "$(dirname "$0")"
ROOT="$PWD"
VENDOR="$ROOT/vendor"

if [ -z "${DESKTOP_PASSWORD:-}" ]; then
  echo "[start] ERROR: DESKTOP_PASSWORD env var is required (no default)." >&2
  echo "[start] Set it in Altare: app Settings -> Variables." >&2
  exit 1
fi
PORT="${PORT:-6080}"
export TZ="${TZ:-America/Los_Angeles}"
export HOME="$VENDOR/home"
export DISPLAY=":99"
mkdir -p "$HOME/Desktop" "$HOME/.config/openbox" "$HOME/.config/pcmanfm/default" \
  "$HOME/.config/libfm" "$HOME/.local/bin" "$HOME/.local/share" "$HOME/.config/tint2" \
  /tmp/bin "/tmp/xdg-runtime-${UID:-1000}"
chmod 700 "/tmp/xdg-runtime-${UID:-1000}" 2>/dev/null || true
export XDG_RUNTIME_DIR="/tmp/xdg-runtime-${UID:-1000}"
# Purge stale icon-theme caches (same tint2/pcmanfm segfault workaround as
# the Docker image — a stale cache from an earlier run is what triggers it).
rm -rf "$HOME/.cache/icon-theme.cache" "$HOME/.cache/gtk-3.0" \
  "$HOME/.icons/.icon-theme.cache" 2>/dev/null || true
find "$HOME/.cache" -maxdepth 2 -name '*icon*cache*' -delete 2>/dev/null || true
echo "[start] NOTE: no root/sudo here either; same no_new_privileges assumptions as the Docker image"

if [ ! -f "$VENDOR/env.sh" ]; then
  echo "[start] vendor/ missing, running install.sh first..."
  bash "$ROOT/install.sh"
fi
source "$VENDOR/env.sh"

# Make sure these are executable regardless of how the repo was checked out.
chmod +x "$ROOT/api.py" 2>/dev/null || true

# xkbcomp where patched Xvfb expects it
ln -sf "$VENDOR/root/usr/bin/xkbcomp" /tmp/bin/xkbcomp

# --- Launchers (same $HOME/.local/bin convention the API's APPS dict uses,
# so /v1/apps/launch works identically to the Docker image) ----------------
cat > "$HOME/.local/bin/google-chrome" <<EOF
#!/bin/sh
PROFILE="$VENDOR/home/.config/google-chrome-cdp"
if ! pgrep -f -- "--user-data-dir=\$PROFILE" >/dev/null 2>&1; then
  rm -f "\$PROFILE/SingletonLock" "\$PROFILE/SingletonSocket" "\$PROFILE/SingletonCookie" \\
        "\$PROFILE/DevToolsActivePort"
fi
exec "$VENDOR/bin/google-chrome" "\$@"
EOF
chmod +x "$HOME/.local/bin/google-chrome"
export PATH="$HOME/.local/bin:$PATH"
# NOTE: v2rayN is Docker-image only here (install.sh does not fetch it on
# this path); /v1/apps/launch {"app":"v2rayn"} correctly answers 404
# "not installed on this deployment" instead of crashing.

# --- Desktop icons (pcmanfm --desktop) + Openbox menu ----------------------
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
  "$VENDOR/chrome-root/opt/google/chrome/product_logo_128.png" "Network;WebBrowser;"
make_icon xterm "Terminal" "xterm" "utilities-terminal" "System;TerminalEmulator;"

cat > "$HOME/.config/openbox/menu.xml" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<openbox_menu xmlns="http://openbox.org/3.4/menu">
  <menu id="root-menu" label="Desktop">
    <item label="Google Chrome"><action name="Execute"><command>$HOME/.local/bin/google-chrome</command></action></item>
    <item label="Terminal"><action name="Execute"><command>xterm</command></action></item>
    <separator/>
    <item label="Reconfigure"><action name="Reconfigure"/></item>
  </menu>
</openbox_menu>
EOF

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

# Same tint2rc shipped for the Docker image (TC only: no systray/launcher,
# task_icon=0 — those segfault tint2 on Altare's no_new_privileges sandbox).
mkdir -p "$HOME/.config/tint2"
cp -f "$ROOT/tint2rc" "$HOME/.config/tint2/tint2rc"

PIDS=()
cleanup() { kill "${PIDS[@]}" 2>/dev/null || true; }
trap cleanup EXIT INT TERM

start_xvfb() {
  "$VENDOR/Xvfb-patched" :99 -screen 0 1280x800x24 \
    -xkbdir "$VENDOR/root/usr/share/X11/xkb" \
    +extension RANDR -nolisten tcp &
  PIDS+=($!)
}
start_openbox() { openbox & PIDS+=($!); }
start_desktop_icons() { pcmanfm --desktop >/dev/null 2>&1 & PIDS+=($!); }
start_taskbar() { tint2 >>/tmp/tint2.log 2>&1 & PIDS+=($!); }
start_chrome() {
  # Logged (not /dev/null) and supervised: a silent crash here used to
  # mean CDP (127.0.0.1:9222) went dead with zero visibility and nothing
  # ever restarted it.
  : > /tmp/chrome.log
  "$HOME/.local/bin/google-chrome" about:blank >>/tmp/chrome.log 2>&1 &
  PIDS+=($!)
}
start_x11vnc() {
  umask 077
  if [ -n "${DESKTOP_VIEW_PASSWORD:-}" ]; then
    printf '%s\n__BEGIN_VIEWONLY__\n%s\n' "$DESKTOP_PASSWORD" "$DESKTOP_VIEW_PASSWORD" > /tmp/vncpass
  else
    printf '%s\n' "$DESKTOP_PASSWORD" > /tmp/vncpass
  fi
  chmod 600 /tmp/vncpass
  x11vnc -display :99 -passwdfile rm:/tmp/vncpass -localhost -forever \
    -shared -noxdamage -ping 15 -quiet &
  PIDS+=($!)
}

echo "[start] Xvfb :99 1280x800"
start_xvfb
sleep 2
if command -v dbus-daemon >/dev/null 2>&1; then
  DBUS_SESSION_BUS_ADDRESS="$(dbus-daemon --session --fork --print-address 2>/dev/null || true)"
  [ -n "$DBUS_SESSION_BUS_ADDRESS" ] && export DBUS_SESSION_BUS_ADDRESS
fi
echo "[start] Openbox + desktop icons (pcmanfm) + taskbar (tint2)"
start_openbox
sleep 1
start_desktop_icons
start_taskbar
echo "[start] x11vnc localhost:5900 (password auth; view-only if DESKTOP_VIEW_PASSWORD set)"
start_x11vnc
sleep 1
echo "[start] Google Chrome"
start_chrome
for i in $(seq 1 15); do
  [ -s "$VENDOR/home/.config/google-chrome-cdp/DevToolsActivePort" ] && break
  sleep 1
done
if [ ! -s "$VENDOR/home/.config/google-chrome-cdp/DevToolsActivePort" ]; then
  # One single, serialized recovery, not a retry loop -- a periodic
  # "restart on CDP failure" supervisor entry here previously stacked up
  # several chrome processes fighting over the same profile lock, since
  # CDP never came up for any of them. Kill every matching process and
  # clear every lock ourselves, once, then try exactly once more.
  echo "[start] Chrome's DevToolsActivePort never appeared; clearing locks and retrying once" >&2
  tail -n 40 /tmp/chrome.log 2>/dev/null | sed 's/^/[chrome] /' >&2
  pkill -f -- "--user-data-dir=$VENDOR/home/.config/google-chrome-cdp" 2>/dev/null || true
  sleep 2
  rm -f "$VENDOR/home/.config/google-chrome-cdp/SingletonLock" \
        "$VENDOR/home/.config/google-chrome-cdp/SingletonSocket" \
        "$VENDOR/home/.config/google-chrome-cdp/SingletonCookie" \
        "$VENDOR/home/.config/google-chrome-cdp/DevToolsActivePort"
  start_chrome
  for i in $(seq 1 15); do
    [ -s "$VENDOR/home/.config/google-chrome-cdp/DevToolsActivePort" ] && break
    sleep 1
  done
  if [ ! -s "$VENDOR/home/.config/google-chrome-cdp/DevToolsActivePort" ]; then
    echo "[start] WARNING: Chrome's CDP still not up after one clean retry; chrome.log tail:" >&2
    tail -n 40 /tmp/chrome.log 2>/dev/null | sed 's/^/[chrome] /' >&2
  fi
fi

# noVNC stays on an internal port; the API (below) owns $PORT and proxies
# everything that isn't /v1/* to it — same split as the Docker image.
echo "[start] noVNC upstream 127.0.0.1:6081, API+proxy on 0.0.0.0:$PORT"
python3 -m websockify --web "$VENDOR/root/usr/share/novnc" \
  "127.0.0.1:6081" localhost:5900 &
WS_PID=$!
PIDS+=($WS_PID)
sleep 1
PORT="$PORT" HOME="$HOME" python3 "$ROOT/api.py" &
API_PID=$!
PIDS+=($API_PID)

# Supervision with backoff, same pattern as docker-entrypoint.sh: restart
# desktop pieces if they die; exit if websockify or the API dies.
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
    echo "[start] $name keeps dying; giving up (logged once, no restart loop)"
    GAVE_UP[$name]=1
    return 0
  fi
  delay="${RESTART_DELAY[$name]:-5}"
  echo "[start] $name died, restarting (backoff ${delay}s)"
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
  if ! pgrep -f "Xvfb-patched :99" >/dev/null; then
    echo "[start] Xvfb died, restarting stack"
    start_xvfb; sleep 2; start_openbox; start_desktop_icons; start_taskbar; start_x11vnc
    pkill -f -- "--user-data-dir=$VENDOR/home/.config/google-chrome-cdp" 2>/dev/null || true
    rm -f "$VENDOR/home/.config/google-chrome-cdp/SingletonLock" \
          "$VENDOR/home/.config/google-chrome-cdp/SingletonSocket" \
          "$VENDOR/home/.config/google-chrome-cdp/SingletonCookie" \
          "$VENDOR/home/.config/google-chrome-cdp/DevToolsActivePort"
    start_chrome
  fi
  supervise Openbox 'pgrep -x openbox' start_openbox
  supervise pcmanfm 'pgrep -x pcmanfm' start_desktop_icons
  supervise tint2 'pgrep -x tint2' start_taskbar
  supervise x11vnc 'pgrep -x x11vnc' start_x11vnc
done
echo "[start] websockify/API exited" >&2
exit 1
