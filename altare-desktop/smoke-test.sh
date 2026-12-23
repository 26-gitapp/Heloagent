#!/usr/bin/env bash
# Build smoke simulating Altare: uid1001 (su desktop in Dockerfile),
# no_new_privileges, stale icon caches, NO dbus (dead bus addresses),
# shipped tint2rc (TC, no launcher/icons). Two cycles: start, verify
# 15s, kill panel+audio, restart same runtime dir, verify again.
set -u
export HOME=/home/desktop DISPLAY=:98
XDG_RUNTIME_DIR="$(mktemp -d /tmp/xdg-test.XXXXXX)"; chmod 700 "$XDG_RUNTIME_DIR"
export XDG_RUNTIME_DIR
export PULSE_SERVER="unix:$XDG_RUNTIME_DIR/pulse/native"
mkdir -p "$HOME/.config/tint2" "$HOME/Desktop" "$HOME/.cache/gtk-3.0"
cp /usr/local/share/helo/tint2rc "$HOME/.config/tint2/tint2rc"
printf 'GARBAGE' > "$HOME/.cache/icon-theme.cache"
printf 'GARBAGE' > "$HOME/.cache/gtk-3.0/icon-cache"
grep -q '^panel_items = TC' "$HOME/.config/tint2/tint2rc" || { echo "tint2rc not TC"; exit 1; }
Xvfb :98 -screen 0 1280x800x24 -nolisten tcp & XVFB=$!
sleep 2
openbox >/dev/null 2>&1 & OB=$!
xterm >/dev/null 2>&1 & XT=$!
fail=0
note(){ echo "SMOKE: $*"; }
for cycle in 1 2; do
  setpriv --no-new-privs tint2 >/tmp/tint2-test.log 2>&1 & PANEL=$!
  setpriv --no-new-privs /usr/local/bin/helo-audio.sh >/tmp/audio-test.log 2>&1 & AUDIO=$!
  # Poll instead of a fixed sleep: helo-audio.sh's own worst case is up to
  # ~15s waiting for "pactl info" plus ~10s waiting for the "helo" sink to
  # list (~25s total) -- a fixed 15s sleep was shorter than that and
  # produced a false "sink missing" failure under slower build-time CPU
  # allocation (seen on GitHub Actions buildx), not a real audio bug. Cap
  # at 30s so a genuinely broken build still fails instead of hanging.
  for i in $(seq 1 60); do
    pactl info >/dev/null 2>&1 && pactl list short sinks 2>/dev/null | grep -qw helo && break
    sleep 0.5
  done
  kill -0 $PANEL 2>/dev/null || { echo "cycle$cycle tint2 DIED"; cat /tmp/tint2-test.log; fail=11; }
  kill -0 $AUDIO 2>/dev/null || { echo "cycle$cycle audio DIED"; cat /tmp/audio-test.log /tmp/pulseaudio*.log 2>/dev/null; fail=12; }
  pactl info >/dev/null 2>&1 || { echo "cycle$cycle pactl FAILED"; cat /tmp/audio-test.log; fail=13; }
  pactl list short sinks 2>/dev/null | grep -qw helo || { echo "cycle$cycle sink missing"; pactl list short sinks; echo "---- audio-test.log ----"; cat /tmp/audio-test.log; fail=14; }
  note "cycle$cycle panel+audio alive, sink ok fail=$fail"
  kill $PANEL $AUDIO 2>/dev/null; sleep 2
  pkill -x pulseaudio 2>/dev/null; sleep 1
done
if [ $fail = 0 ]; then
  setpriv --no-new-privs /usr/local/bin/helo-audio.sh >/tmp/audio-test.log 2>&1 & AUDIO=$!
  for i in $(seq 1 20); do pactl info >/dev/null 2>&1 && break; sleep 0.5; done
  timeout 3 parec --device=helo.monitor --raw --format=s16le --rate=48000 --channels=2 /tmp/smoke.raw || true
  sz=$(stat -c%s /tmp/smoke.raw 2>/dev/null || echo 0)
  echo "parec raw bytes: $sz"
  [ "$sz" -gt 1000 ] || echo "WARN parec silence capture empty (monitor may only flow during playback)"
  kill $AUDIO 2>/dev/null
fi
[ $fail = 0 ] && echo "smoke OK: tint2(TC)+PulseAudio 2 cycles, helo sink, parec, no-dbus, no-new-privs"
kill $XT $OB $XVFB 2>/dev/null
exit $fail
