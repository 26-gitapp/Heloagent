#!/usr/bin/env bash
# Altare desktop runtime: Xvfb + Openbox + x11vnc + noVNC on $PORT.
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
mkdir -p "$HOME/Desktop" "$HOME/.config/openbox" /tmp/bin \
         "/tmp/xdg-runtime-${UID:-1000}"
chmod 700 "/tmp/xdg-runtime-${UID:-1000}" 2>/dev/null || true
export XDG_RUNTIME_DIR="/tmp/xdg-runtime-${UID:-1000}"

if [ ! -f "$VENDOR/env.sh" ]; then
  echo "[start] vendor/ missing, running install.sh first..."
  bash "$ROOT/install.sh"
fi
source "$VENDOR/env.sh"

# xkbcomp where patched Xvfb expects it
ln -sf "$VENDOR/root/usr/bin/xkbcomp" /tmp/bin/xkbcomp

# Openbox menu + desktop entries for Chrome / Firefox / terminal
cat > "$HOME/.config/openbox/menu.xml" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<openbox_menu xmlns="http://openbox.org/3.4/menu">
  <menu id="root-menu" label="Desktop">
    <item label="Google Chrome"><action name="Execute"><command>$VENDOR/bin/google-chrome</command></action></item>
    <item label="Mozilla Firefox"><action name="Execute"><command>$VENDOR/bin/firefox</command></action></item>
    <item label="Terminal"><action name="Execute"><command>xterm</command></action></item>
    <separator/>
    <item label="Reconfigure"><action name="Reconfigure"/></item>
  </menu>
</openbox_menu>
EOF
for app in "google-chrome:Google Chrome" "firefox:Mozilla Firefox"; do
  bin="${app%%:*}"; name="${app#*:}"
  cat > "$HOME/Desktop/$bin.desktop" <<EOF
[Desktop Entry]
Type=Application
Name=$name
Exec=$VENDOR/bin/$bin
Terminal=false
Categories=Network;WebBrowser;
EOF
  chmod +x "$HOME/Desktop/$bin.desktop"
done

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
start_x11vnc() {
  x11vnc -storepasswd "$DESKTOP_PASSWORD" /tmp/vncpass >/dev/null 2>&1
  chmod 600 /tmp/vncpass
  x11vnc -display :99 -rfbauth /tmp/vncpass -localhost -forever \
    -shared -noxdamage -quiet &
  PIDS+=($!)
}

echo "[start] Xvfb :99 1280x800"
start_xvfb
sleep 2
# session dbus (browsers like it; optional)
if command -v dbus-daemon >/dev/null 2>&1; then
  DBUS_SESSION_BUS_ADDRESS="$(dbus-daemon --session --fork --print-address 2>/dev/null || true)"
  [ -n "$DBUS_SESSION_BUS_ADDRESS" ] && export DBUS_SESSION_BUS_ADDRESS
fi
echo "[start] Openbox"
start_openbox
sleep 1
echo "[start] x11vnc localhost:5900 (password auth)"
start_x11vnc
sleep 1
echo "[start] Google Chrome"
"$VENDOR/bin/google-chrome" about:blank >/dev/null 2>&1 &
PIDS+=($!)

echo "[start] noVNC on 0.0.0.0:$PORT"
python3 -m websockify --web "$VENDOR/root/usr/share/novnc" \
  "0.0.0.0:$PORT" localhost:5900 &
WS_PID=$!
PIDS+=($WS_PID)

# simple supervision: restart desktop pieces if they die, exit if websockify dies
while kill -0 "$WS_PID" 2>/dev/null; do
  sleep 5
  pgrep -f "Xvfb-patched :99" >/dev/null || { echo "[start] Xvfb died, restarting"; start_xvfb; sleep 2; start_openbox; start_x11vnc; }
  pgrep -x openbox >/dev/null || { echo "[start] Openbox died, restarting"; start_openbox; }
  pgrep -x x11vnc >/dev/null || { echo "[start] x11vnc died, restarting"; start_x11vnc; }
done
echo "[start] websockify exited" >&2
exit 1
