#!/usr/bin/env bash
# Helo Desktop entrypoint: Xvfb + Openbox + x11vnc + noVNC.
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
mkdir -p "$HOME/Desktop" "$HOME/.config/openbox" /tmp/xdg-runtime
chmod 700 /tmp/xdg-runtime 2>/dev/null || true
export XDG_RUNTIME_DIR=/tmp/xdg-runtime

# Browser launchers with container-safe flags.
mkdir -p "$HOME/.local/bin"
cat > "$HOME/.local/bin/google-chrome" <<'EOF'
#!/bin/sh
exec /usr/bin/google-chrome --no-sandbox --disable-dev-shm-usage \
  --disable-gpu --no-first-run --disable-dev-shm-usage "$@"
EOF
cat > "$HOME/.local/bin/firefox" <<'EOF'
#!/bin/sh
exec /opt/firefox/firefox "$@"
EOF
chmod +x "$HOME/.local/bin/google-chrome" "$HOME/.local/bin/firefox"
export PATH="$HOME/.local/bin:$PATH"

# Openbox right-click menu + desktop entries.
cat > "$HOME/.config/openbox/menu.xml" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<openbox_menu xmlns="http://openbox.org/3.4/menu">
  <menu id="root-menu" label="Desktop">
    <item label="Google Chrome"><action name="Execute"><command>$HOME/.local/bin/google-chrome</command></action></item>
    <item label="Mozilla Firefox"><action name="Execute"><command>$HOME/.local/bin/firefox</command></action></item>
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
Exec=$HOME/.local/bin/$bin
Terminal=false
Categories=Network;WebBrowser;
EOF
  chmod +x "$HOME/Desktop/$bin.desktop"
done

PIDS=()
cleanup() { kill "${PIDS[@]}" 2>/dev/null || true; }
trap cleanup EXIT INT TERM

start_xvfb() {
  Xvfb :99 -screen 0 1280x800x24 +extension RANDR -nolisten tcp &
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

echo "[desktop] Xvfb :99 1280x800"
start_xvfb
sleep 2
if command -v dbus-daemon >/dev/null 2>&1; then
  DBUS_SESSION_BUS_ADDRESS="$(dbus-daemon --session --fork --print-address 2>/dev/null || true)"
  [ -n "$DBUS_SESSION_BUS_ADDRESS" ] && export DBUS_SESSION_BUS_ADDRESS
fi
echo "[desktop] Openbox"
start_openbox
sleep 1
echo "[desktop] x11vnc localhost:5900 (password auth)"
start_x11vnc
sleep 1
echo "[desktop] Google Chrome"
"$HOME/.local/bin/google-chrome" about:blank >/dev/null 2>&1 &
PIDS+=($!)

echo "[desktop] noVNC on 0.0.0.0:$PORT"
websockify --web /usr/share/novnc "0.0.0.0:$PORT" localhost:5900 &
WS_PID=$!
PIDS+=($WS_PID)

# Supervision: restart desktop pieces if they die, exit if websockify dies.
while kill -0 "$WS_PID" 2>/dev/null; do
  sleep 5
  pgrep -x Xvfb >/dev/null || { echo "[desktop] Xvfb died, restarting"; start_xvfb; sleep 2; start_openbox; start_x11vnc; }
  pgrep -x openbox >/dev/null || { echo "[desktop] Openbox died, restarting"; start_openbox; }
  pgrep -x x11vnc >/dev/null || { echo "[desktop] x11vnc died, restarting"; start_x11vnc; }
done
echo "[desktop] websockify exited" >&2
exit 1
