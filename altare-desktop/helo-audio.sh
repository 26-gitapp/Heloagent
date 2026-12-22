#!/usr/bin/env bash
# Helo audio: PipeWire user-mode, no wireplumber (dies on Altare dbus;
# silent paplay loop below drives the null sink clock).
# Uses a real session D-Bus address when one is already reachable; falls
# back to a dead socket (fails fast instead of hanging on NoReply) only
# when none is. No root.
# pipewire + pipewire-pulse; null sink "helo" default output, API records
# helo.monitor via parec.
set -u
: "${XDG_RUNTIME_DIR:?XDG_RUNTIME_DIR required}"
mkdir -p "$XDG_RUNTIME_DIR/pulse"
chmod 700 "$XDG_RUNTIME_DIR" "$XDG_RUNTIME_DIR/pulse" 2>/dev/null || true
export PIPEWIRE_RUNTIME_DIR="$XDG_RUNTIME_DIR"
export PULSE_SERVER="unix:$XDG_RUNTIME_DIR/pulse/native"
# Prefer a REAL, already-reachable session bus if one exists (e.g. the
# dbus-daemon docker-entrypoint.sh/start.sh starts before this script
# runs) over a synthetic dead socket — a previous version of this script
# always clobbered DBUS_SESSION_BUS_ADDRESS with the dead-socket trick
# below, which broke audio even on hosts where a working bus was right
# there. Only fall back to "fail fast on a nonexistent socket" (instead of
# hanging on NoReply) when no session bus is actually reachable. There is
# no real system bus either way, so that one always points at the dead
# socket.
_bus_is_reachable() {
  case "$1" in
    unix:path=*)
      p="${1#unix:path=}"; p="${p%%,*}"
      [ -S "$p" ]
      ;;
    unix:abstract=*) [ -n "$1" ] ;;  # abstract sockets have no path to stat; trust it
    *) return 1 ;;
  esac
}
export DBUS_SYSTEM_BUS_ADDRESS="unix:path=$XDG_RUNTIME_DIR/no-dbus"
if _bus_is_reachable "${DBUS_SESSION_BUS_ADDRESS:-}"; then
  echo "[audio] using existing session bus: $DBUS_SESSION_BUS_ADDRESS" >&2
else
  echo "[audio] no reachable session bus, using dead-socket fast-fail" >&2
  export DBUS_SESSION_BUS_ADDRESS="unix:path=$XDG_RUNTIME_DIR/no-dbus"
fi

# Single instance: if another helo-audio holds the lock, exit quietly.
exec 9>"$XDG_RUNTIME_DIR/helo-audio.lock"
if ! flock -n 9; then echo "[audio] already running, exiting"; exit 0; fi

# Clean stale pieces/sockets from a previous cycle (pulse socket
# "Address already in use" on restart).
pkill -x pipewire-pulse 2>/dev/null || true
pkill -x wireplumber 2>/dev/null || true
pkill -x pipewire 2>/dev/null || true
sleep 1
rm -f "$XDG_RUNTIME_DIR/pulse/native" "$XDG_RUNTIME_DIR/pipewire-0" \
      "$XDG_RUNTIME_DIR/pipewire-0.lock" "$XDG_RUNTIME_DIR/pipewire-0-manager" \
      "$XDG_RUNTIME_DIR/pipewire-0-manager.lock"

# Disable rtkit/dbus/portal/jack-dbus probing, and the access module's
# flatpak-sandbox check, in pipewire + pipewire-pulse. These are all
# optional desktop-session features this headless, single-tenant,
# no-untrusted-client container doesn't need; "ifexists nofail" makes
# each a safe no-op if a module isn't present, and — more importantly —
# stops a module-access flatpak check that errors out in this container
# (no /.flatpak-info) from silently refusing local clients like pactl,
# which is the leading suspect for "pactl info" failing even once
# pipewire itself is up.
for d in pipewire pipewire-pulse; do
  mkdir -p "$HOME/.config/$d/${d}.conf.d"
  cat > "$HOME/.config/$d/${d}.conf.d/99-helo.conf" <<'EOF'
context.modules = [
    { name = libpipewire-module-rt
      args = { nice.level = 0 rt.prio = 0 rtkit.enabled = false }
      flags = [ ifexists nofail ]
    }
    { name = libpipewire-module-portal
      flags = [ ifexists nofail ]
    }
    { name = libpipewire-module-jackdbus-detect
      flags = [ ifexists nofail ]
    }
    { name = libpipewire-module-access
      args = { access.allowed = [ * ] }
      flags = [ ifexists nofail ]
    }
]
EOF
done

PIDS=()
cleanup() {
  kill "${PIDS[@]}" 2>/dev/null || true
  sleep 1
  kill -9 "${PIDS[@]}" 2>/dev/null || true
  rm -f "$XDG_RUNTIME_DIR/pulse/native" "$XDG_RUNTIME_DIR/pipewire-0" \
        "$XDG_RUNTIME_DIR/pipewire-0.lock"
}
trap cleanup EXIT INT TERM

# Truncate so a failure dump below is from THIS attempt only — the previous
# "tail -n 5" was easy to misread as the live error when it was actually
# whatever the earliest attempt happened to leave behind.
: > /tmp/pipewire.log
: > /tmp/pipewire-pulse.log

pipewire >>/tmp/pipewire.log 2>&1 & PIDS+=($!)
PW_PID=$!
for i in $(seq 1 20); do
  [ -S "$XDG_RUNTIME_DIR/pipewire-0" ] && break
  if ! kill -0 "$PW_PID" 2>/dev/null; then
    wait "$PW_PID" 2>/dev/null
    echo "[audio] pipewire process exited early (code $?), before creating its socket" >&2
    break
  fi
  sleep 0.5
done
pipewire-pulse >>/tmp/pipewire-pulse.log 2>&1 & PIDS+=($!)
PP_PID=$!
sleep 1
kill -0 "$PP_PID" 2>/dev/null || { wait "$PP_PID" 2>/dev/null; echo "[audio] pipewire-pulse process exited early (code $?)" >&2; }

ok=0
for i in $(seq 1 30); do
  if pactl info >/dev/null 2>&1; then ok=1; break; fi
  sleep 0.5
done
if [ "$ok" != 1 ]; then
  echo "[audio] pipewire-pulse did not come up" >&2
  echo "[audio] ---- pipewire.log (this attempt) ----" >&2
  tail -n 60 /tmp/pipewire.log >&2 2>/dev/null
  echo "[audio] ---- pipewire-pulse.log (this attempt) ----" >&2
  tail -n 60 /tmp/pipewire-pulse.log >&2 2>/dev/null
  exit 1
fi
if ! pactl list short sinks 2>/dev/null | grep -qw helo; then
  pw-cli create-node adapter '{ factory.name=support.null-audio-sink node.name=helo node.description=Helo media.class=Audio/Sink object.linger=true node.always-process=true audio.position=[ FL FR ] }' >>/tmp/pipewire.log 2>&1 || true
fi
for i in $(seq 1 20); do
  pactl list short sinks 2>/dev/null | grep -qw helo && break
  sleep 0.5
done
pactl suspend-sink helo 0 2>/dev/null || true
pactl set-default-sink helo 2>/dev/null || true
pactl set-default-source helo.monitor 2>/dev/null || true
# Silent driver stream: without wireplumber the null sink has no clock
# driver, so helo.monitor produces no samples (parec empty). A silent
# ffmpeg playback into helo keeps the sink running.
ffmpeg -nostdin -loglevel error -y -f lavfi -i anullsrc=channel_layout=stereo:sample_rate=48000 -t 2 /tmp/helo-silence.wav 2>/dev/null
( while :; do paplay --device=helo /tmp/helo-silence.wav >>/tmp/paplay-silence.log 2>&1 || sleep 1; done ) & PIDS+=($!)
echo "[audio] PipeWire up, default sink: $(pactl get-default-sink 2>/dev/null)"
wait -n "${PIDS[@]}"
echo "[audio] a PipeWire piece exited" >&2
exit 1
