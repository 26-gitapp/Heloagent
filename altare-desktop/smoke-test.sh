#!/usr/bin/env bash
# Build smoke simulating Altare: uid1001 (su desktop in Dockerfile),
# no_new_privileges, stale icon caches, NO dbus (dead bus addresses),
# shipped tint2rc (TC, no launcher/icons).
#
# Audio is no longer a background daemon (see api.py's /v1/audio/record):
# it captures on demand from a live Chrome tab via CDP, which only exists
# at runtime, not during this build-time smoke test -- so there is
# nothing audio-related left to smoke-test here. This now only verifies
# the taskbar survives the same no-dbus/no-new-privs/stale-cache
# conditions the Docker image's desktop runs under.
set -u
export HOME=/home/desktop DISPLAY=:98
XDG_RUNTIME_DIR="$(mktemp -d /tmp/xdg-test.XXXXXX)"; chmod 700 "$XDG_RUNTIME_DIR"
export XDG_RUNTIME_DIR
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
  sleep 3
  kill -0 $PANEL 2>/dev/null || { echo "cycle$cycle tint2 DIED"; cat /tmp/tint2-test.log; fail=11; }
  note "cycle$cycle panel alive fail=$fail"
  kill $PANEL 2>/dev/null; sleep 1
done
command -v ffmpeg >/dev/null 2>&1 || { echo "ffmpeg missing (needed for /v1/audio/record's webm->mp3 step)"; fail=15; }
[ $fail = 0 ] && echo "smoke OK: tint2(TC) 2 cycles, no-dbus, no-new-privs, ffmpeg present"
kill $XT $OB $XVFB 2>/dev/null
exit $fail
