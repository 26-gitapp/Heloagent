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

# PulseAudio's own core still probes D-Bus on startup, but on a real
# build (PulseAudio 16.1 / Ubuntu 24.04) there is no way to switch that
# off at all: "--enable-dbus=no" isn't a real CLI flag ("unrecognized
# option"), and "enable-dbus" isn't a real daemon.conf key either
# ("Unknown lvalue") -- this PulseAudio build dropped that setting
# entirely. Both attempts just made pulseaudio refuse to start, which is
# strictly worse than the thing they were trying to prevent. So: don't
# try to disable D-Bus probing at all. It only produces WARNING-level log
# lines (not fatal) once a dead socket makes it fail fast instead of
# hanging on NoReply, which is all the dead-socket addresses below do.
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
cat > "$XDG_RUNTIME_DIR/helo-pulse.pa" <<EOF
load-module module-native-protocol-unix socket=$XDG_RUNTIME_DIR/pulse/native auth-anonymous=yes auth-cookie-enabled=no
load-module module-null-sink sink_name=helo sink_properties=device.description=Helo
set-default-sink helo
set-default-source helo.monitor
EOF

# --disable-shm (a real, documented flag, unlike the two D-Bus options
 # tried and removed earlier): the native protocol uses shared memory by
# default, and "Connection terminated" right after a successful connect
# (confirmed via the real client error below) is the classic symptom of
# an SHM negotiation failing -- plausible here since the exact same image
# works fine on a plain Lightsail VM but not on Altare's more restricted
# sandbox. Falls back to plain socket I/O, which is slower but doesn't
# depend on SHM/memfd being available at all.
: > /tmp/pulseaudio.log
pulseaudio --daemonize=no -n -F "$XDG_RUNTIME_DIR/helo-pulse.pa" \
  --exit-idle-time=-1 --disallow-exit=1 --use-pid-file=no --disable-shm=yes \
  --log-target=file:/tmp/pulseaudio.log \
  >>/tmp/pulseaudio.log 2>&1 &
PA_PID=$!
PIDS+=($PA_PID)

ok=0
pactl_err=""
for i in $(seq 1 30); do
  # Capture pactl's own error text (not just success/fail) -- we need to
  # see WHY the client fails, not just that it did, since the daemon
  # process and its socket file can both be confirmed present while the
  # client still never connects (timeout vs explicit refusal are very
  # different problems). timeout 1 also stops a hung pactl call from
  # silently eating most of the 15s budget in a single attempt.
  if pactl_err=$(timeout 1 pactl info 2>&1 >/dev/null); then ok=1; break; fi
  if ! kill -0 "$PA_PID" 2>/dev/null; then
    wait "$PA_PID" 2>/dev/null
    echo "[audio] pulseaudio exited early (code $?), before answering pactl" >&2
    break
  fi
  sleep 0.5
done
if [ "$ok" != 1 ]; then
  echo "[audio] pulseaudio did not come up" >&2
  echo "[audio] last 'pactl info' error: ${pactl_err:-<empty>}" >&2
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
