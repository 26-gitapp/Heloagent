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
    unix:abstract=*) [ -n "$1" ] ;;
    *) return 1 ;;
  esac
}
# Socket existing is NOT enough: on Altare the inherited session bus
# socket existed but never replied to this user (cross-user bus), and
# PipeWire modules hung on NoReply until pipewire-pulse failed. Ping the
# bus with a short timeout; only a bus that actually answers is used.
_bus_answers() {
  _bus_is_reachable "$1" || return 1
  command -v dbus-send >/dev/null 2>&1 || return 0
  timeout 3 dbus-send --bus="$1" --print-reply --reply-timeout=2000 \
    --dest=org.freedesktop.DBus /org/freedesktop/DBus \
    org.freedesktop.DBus.Peer.Ping >/dev/null 2>&1
}
export DBUS_SYSTEM_BUS_ADDRESS="unix:path=$XDG_RUNTIME_DIR/no-dbus"
if _bus_answers "${DBUS_SESSION_BUS_ADDRESS:-}"; then
  echo "[audio] using responsive session bus: $DBUS_SESSION_BUS_ADDRESS" >&2
elif command -v dbus-daemon >/dev/null 2>&1 && \
     dbus-daemon --session --fork --address="unix:path=$XDG_RUNTIME_DIR/bus" 2>/dev/null; then
  # Own bus as this same user (ubuntu/uid1001 on Altare): the fix for the
  # cross-user NoReply death. Entrypoint normally already started it.
  export DBUS_SESSION_BUS_ADDRESS="unix:path=$XDG_RUNTIME_DIR/bus"
  echo "[audio] started own session bus: $DBUS_SESSION_BUS_ADDRESS" >&2
else
  echo "[audio] no responsive session bus, using dead-socket fast-fail" >&2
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

# Strip the desktop-session modules that die/refuse clients here
# (rt/rtkit, portal, jackdbus-detect, access/flatpak check). A conf.d
# fragment only APPENDS to context.modules, it cannot remove stock
# modules -- that is why the previous 99-helo.conf still left portal/
# jackdbus/access loaded and erroring on Altare. So write a full user
# config derived from the stock one with those module blocks removed.
python3 - <<'PYEOF'
import os, pathlib, re
home = pathlib.Path(os.environ["HOME"])
drop = ("libpipewire-module-rt", "libpipewire-module-portal",
        "libpipewire-module-jackdbus-detect", "libpipewire-module-access")
for name in ("pipewire", "pipewire-pulse"):
    src = pathlib.Path(f"/usr/share/pipewire/{name}.conf")
    if not src.exists():
        continue
    text = src.read_text()
    out, i = [], 0
    # Remove each { name = libpipewire-module-X ... } block (brace-aware).
    while True:
        m = re.search(r"\{\s*name\s*=\s*(libpipewire-module-[\w-]+)", text[i:])
        if not m:
            out.append(text[i:]); break
        start = i + m.start()
        depth, j = 0, start
        while j < len(text):
            if text[j] == "{": depth += 1
            elif text[j] == "}":
                depth -= 1
                if depth == 0: break
            j += 1
        if m.group(1) in drop:
            out.append(text[i:start])
            out.append(f"# helo: removed {m.group(1)} (dies/refuses clients on Altare)\n")
        else:
            out.append(text[i:j + 1])
        i = j + 1
    dst = home / ".config" / name / f"{name}.conf"
    dst.parent.mkdir(parents=True, exist_ok=True)
    dst.write_text("".join(out))
    # Remove the old append-only fragment so it cannot re-add them.
    frag = home / ".config" / name / f"{name}.conf.d" / "99-helo.conf"
    frag.unlink(missing_ok=True)
PYEOF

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
