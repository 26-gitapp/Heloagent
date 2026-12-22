#!/usr/bin/env bash
# Build-time smoke simulating Altare: uid1001, no_new_privileges, stale
# icon caches, no /run/dbus. lxpanel + PipeWire must stay up 15s, null
# sink present, parec captures silence wav from helo.monitor.
set -u
export HOME=/home/desktop DISPLAY=:98
XDG_RUNTIME_DIR="$(mktemp -d /tmp/xdg-test.XXXXXX)"; chmod 700 "$XDG_RUNTIME_DIR"
export XDG_RUNTIME_DIR PIPEWIRE_RUNTIME_DIR="$XDG_RUNTIME_DIR"
export PULSE_SERVER="unix:$XDG_RUNTIME_DIR/pulse/native"
mkdir -p "$HOME/.config/lxpanel/default/panels" "$HOME/.local/share/applications" "$HOME/Desktop"
cp /usr/local/share/helo/lxpanel-panel "$HOME/.config/lxpanel/default/panels/panel"
cp "$HOME"/Desktop/*.desktop "$HOME/.local/share/applications/" 2>/dev/null || true
rm -rf "$HOME/.cache/icon-theme.cache" "$HOME/.cache/gtk-3.0"
find "$HOME/.cache" -maxdepth 2 -name '*icon*cache*' -delete 2>/dev/null || true
DBUS_SESSION_BUS_ADDRESS="$(dbus-daemon --session --fork --print-address)"; export DBUS_SESSION_BUS_ADDRESS
Xvfb :98 -screen 0 1280x800x24 -nolisten tcp & XVFB=$!
sleep 2
openbox >/dev/null 2>&1 & OB=$!
setpriv --no-new-privs lxpanel --profile default >/tmp/lxpanel-test.log 2>&1 & PANEL=$!
setpriv --no-new-privs /usr/local/bin/helo-audio.sh >/tmp/audio-test.log 2>&1 & AUDIO=$!
sleep 15
fail=0
kill -0 $PANEL 2>/dev/null || { echo "lxpanel DIED"; cat /tmp/lxpanel-test.log; fail=1; }
kill -0 $AUDIO 2>/dev/null || { echo "audio DIED"; cat /tmp/audio-test.log /tmp/pipewire*.log /tmp/wireplumber.log 2>/dev/null; fail=1; }
pactl info >/dev/null 2>&1 || { echo "pactl FAILED"; cat /tmp/audio-test.log; fail=1; }
pactl list short sinks 2>/dev/null | grep -qw helo || { echo "null sink missing"; pactl list short sinks; fail=1; }
if [ $fail = 0 ]; then
  timeout 3 parec --device=helo.monitor --file-format=wav /tmp/smoke.wav || true
  sz=$(stat -c%s /tmp/smoke.wav 2>/dev/null || echo 0)
  echo "parec wav bytes: $sz"
  [ "$sz" -gt 1000 ] || { echo "parec capture too small"; fail=1; }
fi
[ $fail = 0 ] && echo "smoke OK: lxpanel+PipeWire alive 15s, helo sink, parec capture, no-new-privs"
kill $PANEL $AUDIO $OB $XVFB 2>/dev/null
exit $fail
