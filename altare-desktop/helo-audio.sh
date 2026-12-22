#!/usr/bin/env bash
# Helo audio: PipeWire user-mode stack (no system D-Bus, no root).
# pipewire + wireplumber + pipewire-pulse; a null sink "helo" is the
# default output so Chrome plays into it and the API records helo.monitor
# via parec (PulseAudio client protocol served by pipewire-pulse).
set -u
: "${XDG_RUNTIME_DIR:?XDG_RUNTIME_DIR required}"
mkdir -p "$XDG_RUNTIME_DIR/pulse"
chmod 700 "$XDG_RUNTIME_DIR" "$XDG_RUNTIME_DIR/pulse" 2>/dev/null || true
export PIPEWIRE_RUNTIME_DIR="$XDG_RUNTIME_DIR"
export PULSE_SERVER="unix:$XDG_RUNTIME_DIR/pulse/native"

PIDS=()
cleanup() { kill "${PIDS[@]}" 2>/dev/null || true; }
trap cleanup EXIT INT TERM

pipewire >>/tmp/pipewire.log 2>&1 & PIDS+=($!)
for i in $(seq 1 20); do [ -S "$XDG_RUNTIME_DIR/pipewire-0" ] && break; sleep 0.5; done
wireplumber >>/tmp/wireplumber.log 2>&1 & PIDS+=($!)
pipewire-pulse >>/tmp/pipewire-pulse.log 2>&1 & PIDS+=($!)

ok=0
for i in $(seq 1 30); do
  if pactl info >/dev/null 2>&1; then ok=1; break; fi
  sleep 0.5
done
if [ "$ok" != 1 ]; then
  echo "[audio] pipewire-pulse did not come up" >&2
  tail -n 5 /tmp/pipewire.log /tmp/wireplumber.log /tmp/pipewire-pulse.log >&2 2>/dev/null
  exit 1
fi
if ! pactl list short sinks 2>/dev/null | grep -qw helo; then
  pw-cli create-node adapter '{ factory.name=support.null-audio-sink node.name=helo node.description=Helo media.class=Audio/Sink object.linger=true audio.position=[ FL FR ] }' >>/tmp/pipewire.log 2>&1 || true
fi
for i in $(seq 1 20); do
  pactl list short sinks 2>/dev/null | grep -qw helo && break
  sleep 0.5
done
pactl set-default-sink helo 2>/dev/null || true
pactl set-default-source helo.monitor 2>/dev/null || true
echo "[audio] PipeWire up, default sink: $(pactl get-default-sink 2>/dev/null)"
wait -n "${PIDS[@]}"
echo "[audio] a PipeWire piece exited" >&2
exit 1
