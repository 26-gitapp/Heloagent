#!/usr/bin/env bash
# Helo audio: plain PulseAudio, not PipeWire, and no D-Bus at all.
#
# Evidence from real Altare runs ruled out every D-Bus theory we tried:
# a dead socket, then "use whatever session bus is already there", then
# "start our own private, same-user session bus" (pid confirmed, address
# confirmed reachable) -- PipeWire's rt/portal/jackdbus-detect/access
# modules still failed the exact same way ("Did not receive a reply")
# against our own freshly created bus. That rules out "wrong user" as the
# cause and points at something about D-Bus itself being unusable here at
# a level no amount of userspace bus-wrangling can fix.
#
# So this script no longer touches D-Bus in any way. Classic PulseAudio
# (not PipeWire's pulse-compatible emulation layer) starts from a custom,
# minimal script that loads only module-null-sink + module-native-
# protocol-unix -- nothing that ever calls into D-Bus (no module-x11-bell,
# no module-bluetooth-discover, no dbus-protocol). PulseAudio's realtime
# scheduling via rtkit is optional and already degrades to a log line
# instead of failing hard, unlike PipeWire's handling of the same failure.
#
# Null sink "helo" is the default output; the API records from
# helo.monitor via parec, exactly as before -- that part of the contract
# (GET /v1/audio/status, POST /v1/audio/record) is unchanged.
set -u
: "${XDG_RUNTIME_DIR:?XDG_RUNTIME_DIR required}"
mkdir -p "$XDG_RUNTIME_DIR/pulse"
chmod 700 "$XDG_RUNTIME_DIR" "$XDG_RUNTIME_DIR/pulse" 2>/dev/null || true
export PULSE_SERVER="unix:$XDG_RUNTIME_DIR/pulse/native"

# PulseAudio's own CORE (separate from any module we load) still tries
# D-Bus by default on startup -- "-n" only skips the default *script*,
# not this. There is NO "--enable-dbus" command-line flag (confirmed on a
# real build: "pulseaudio: unrecognized option '--enable-dbus=no'", which
# made pulseaudio refuse to start at all -- that flag was simply wrong,
# not a D-Bus problem). enable-dbus is only a daemon.conf key, so it has
# to go in an actual daemon.conf file. The dead-socket addresses are
# belt-and-suspenders in case anything still probes D-Bus regardless --
# fails fast instead of hanging on NoReply.
export DBUS_SESSION_BUS_ADDRESS="unix:path=$XDG_RUNTIME_DIR/no-dbus"
export DBUS_SYSTEM_BUS_ADDRESS="unix:path=$XDG_RUNTIME_DIR/no-dbus"

# Single instance: if another helo-audio holds the lock, exit quietly.
exec 9>"$XDG_RUNTIME_DIR/helo-audio.lock"
if ! flock -n 9; then echo "[audio] already running, exiting"; exit 0; fi

# Clean stale pieces/sockets from a previous cycle.
pkill -x pulseaudio 2>/dev/null || true
sleep 1
rm -f "$XDG_RUNTIME_DIR/pulse/native" "$XDG_RUNTIME_DIR/pulse/pid"

PIDS=()
cleanup() {
  kill "${PIDS[@]}" 2>/dev/null || true
  sleep 1
  kill -9 "${PIDS[@]}" 2>/dev/null || true
  rm -f "$XDG_RUNTIME_DIR/pulse/native"
}
trap cleanup EXIT INT TERM

# Minimal startup script: ONLY a null sink and the client socket. No
# default.pa, so nothing dbus/bluetooth/rtp/x11-bell related is ever
# loaded -- there is no D-Bus dependency left to fail.
# Real fix for the D-Bus core probing: a per-user daemon.conf with
# enable-dbus = no (there is no "-n"-equivalent flag for this; "-n" only
# skips the startup *script*, not daemon.conf, and there is no CLI flag
# for it either -- it must be a config file key).
mkdir -p "$HOME/.config/pulse"
cat > "$HOME/.config/pulse/daemon.conf" <<'EOF'
enable-dbus = no
EOF

cat > "$XDG_RUNTIME_DIR/helo-pulse.pa" <<EOF
load-module module-native-protocol-unix socket=$XDG_RUNTIME_DIR/pulse/native auth-anonymous=1
load-module module-null-sink sink_name=helo sink_properties=device.description=Helo
set-default-sink helo
set-default-source helo.monitor
EOF

: > /tmp/pulseaudio.log
pulseaudio --daemonize=no -n -F "$XDG_RUNTIME_DIR/helo-pulse.pa" \
  --exit-idle-time=-1 --disallow-exit=1 --use-pid-file=no \
  --log-target=file:/tmp/pulseaudio.log \
  >>/tmp/pulseaudio.log 2>&1 &
PA_PID=$!
PIDS+=($PA_PID)

ok=0
for i in $(seq 1 30); do
  if pactl info >/dev/null 2>&1; then ok=1; break; fi
  if ! kill -0 "$PA_PID" 2>/dev/null; then
    wait "$PA_PID" 2>/dev/null
    echo "[audio] pulseaudio exited early (code $?), before answering pactl" >&2
    break
  fi
  sleep 0.5
done
if [ "$ok" != 1 ]; then
  echo "[audio] pulseaudio did not come up" >&2
  if kill -0 "$PA_PID" 2>/dev/null; then
    echo "[audio] pulseaudio process (pid $PA_PID) is still alive -- socket/pactl just never answered in time" >&2
  else
    echo "[audio] pulseaudio process (pid $PA_PID) is NOT alive anymore" >&2
  fi
  if [ -S "$XDG_RUNTIME_DIR/pulse/native" ]; then
    echo "[audio] socket file $XDG_RUNTIME_DIR/pulse/native DOES exist" >&2
  else
    echo "[audio] socket file $XDG_RUNTIME_DIR/pulse/native does NOT exist" >&2
  fi
  echo "[audio] ---- pulseaudio.log (this attempt) ----" >&2
  tail -n 150 /tmp/pulseaudio.log >&2 2>/dev/null
  exit 1
fi
for i in $(seq 1 20); do
  pactl list short sinks 2>/dev/null | grep -qw helo && break
  sleep 0.5
done
pactl set-default-sink helo 2>/dev/null || true
pactl set-default-source helo.monitor 2>/dev/null || true

# Belt-and-suspenders clock driver: PulseAudio's null sink runs its own
# internal timer (unlike PipeWire's, it does not need wireplumber), so
# this is likely unnecessary here -- kept cheap and harmless in case
# parec ever sees it differently.
if command -v ffmpeg >/dev/null 2>&1; then
  ffmpeg -nostdin -loglevel error -y -f lavfi \
    -i anullsrc=channel_layout=stereo:sample_rate=48000 -t 2 \
    "$XDG_RUNTIME_DIR/helo-silence.wav" 2>/dev/null
  ( while :; do
      paplay --device=helo "$XDG_RUNTIME_DIR/helo-silence.wav" >>/tmp/paplay-silence.log 2>&1 || sleep 1
    done ) &
  PIDS+=($!)
fi

echo "[audio] PulseAudio up, default sink: $(pactl get-default-sink 2>/dev/null)"
wait "$PA_PID"
echo "[audio] pulseaudio exited" >&2
exit 1
