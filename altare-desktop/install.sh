#!/usr/bin/env bash
# Altare desktop installer: no root needed.
# Downloads Ubuntu/Debian .debs + Google Chrome + Mozilla Firefox and
# extracts everything under ./vendor/. Idempotent: re-running skips
# downloads that already exist.
set -euo pipefail
cd "$(dirname "$0")"
ROOT="$PWD"
VENDOR="$ROOT/vendor"
DEBS="$VENDOR/debs"
mkdir -p "$DEBS" "$VENDOR/root" "$VENDOR/home" "$VENDOR/bin" \
         "$VENDOR/apt/lists/partial" "$VENDOR/apt/cache/archives/partial"

log() { echo "[install] $*"; }

# ---------- distro / apt sources ----------
. /etc/os-release
CODENAME="${VERSION_CODENAME:-noble}"
case "${ID:-ubuntu}" in
  debian)
    cat > "$VENDOR/apt/sources.list" <<EOF
deb http://deb.debian.org/debian $CODENAME main contrib non-free non-free-firmware
deb http://deb.debian.org/debian $CODENAME-updates main contrib non-free non-free-firmware
deb http://security.debian.org/debian-security $CODENAME-security main contrib non-free non-free-firmware
EOF
    ;;
  *)
    cat > "$VENDOR/apt/sources.list" <<EOF
deb http://archive.ubuntu.com/ubuntu $CODENAME main restricted universe multiverse
deb http://archive.ubuntu.com/ubuntu $CODENAME-updates main restricted universe multiverse
deb http://archive.ubuntu.com/ubuntu $CODENAME-security main restricted universe multiverse
EOF
    ;;
esac
log "distro: ${ID:-?} $CODENAME"

APT_OPTS=(
  -o "Dir::Etc::sourcelist=$VENDOR/apt/sources.list"
  -o "Dir::Etc::sourceparts=-"
  -o "Dir::State::lists=$VENDOR/apt/lists"
  -o "Dir::Cache=$VENDOR/apt/cache"
  -o "APT::Architecture=amd64"
)
apt-get "${APT_OPTS[@]}" update -qq

# ---------- package set ----------
# Core desktop + browser shared libraries. t64 names are Ubuntu noble;
# plain names are Debian / older Ubuntu. Missing alternatives are skipped.
PKGS=(
  xvfb x11-xkb-utils xkb-data openbox x11vnc novnc xterm dbus dbus-x11
  pcmanfm gvfs tint2 wmctrl xdotool scrot xclip tesseract-ocr tesseract-ocr-eng
  pipewire pipewire-pulse pulseaudio-utils ffmpeg
  adwaita-icon-theme hicolor-icon-theme desktop-file-utils xdg-utils
  fonts-noto-core fonts-dejavu-core fonts-liberation fontconfig
  libnss3 libnspr4 libatk1.0-0t64 libatk1.0-0 libatk-bridge2.0-0t64
  libatk-bridge2.0-0 libcups2t64 libcups2 libdrm2 libxkbcommon0
  libxcomposite1 libxdamage1 libxfixes3 libxrandr2 libgbm1
  libasound2t64 libasound2 libpango-1.0-0 libcairo2
  libatspi2.0-0t64 libatspi2.0-0 libx11-6 libxcb1 libxext6 libxi6
  libxtst6 libgtk-3-0t64 libgtk-3-0 libdbus-glib-1-2 libxt6
  libxshmfence1 libgl1 libegl1 libvulkan1
)

# Resolve full dependency closure so a minimal runtime image still works.
log "resolving dependency closure..."
mapfile -t CLOSURE < <(
  apt-cache "${APT_OPTS[@]}" depends --recurse --no-recommends \
    --no-suggests --no-conflicts --no-breaks --no-replaces --no-enhances \
    "${PKGS[@]}" 2>/dev/null \
  | grep -E '^[A-Za-z0-9]' | sort -u
)
log "closure: ${#CLOSURE[@]} packages"

# Never vendor the C library / loader: mixing an extracted libc with the
# system loader crashes everything. The runtime image provides these.
SKIP=" libc6 libgcc-s1 gcc-14-base gcc-13-base gcc-12-base "

cd "$DEBS"
TODO=()
for pkg in "${CLOSURE[@]}"; do
  case "$SKIP" in *" $pkg "*) continue;; esac
  # virtual / arch-qualified names apt-cache sometimes emits
  case "$pkg" in *:*|*'<'*) continue;; esac
  if compgen -G "${pkg}_*.deb" > /dev/null; then continue; fi
  TODO+=("$pkg")
done
log "downloading ${#TODO[@]} debs (parallel)..."
printf '%s\n' "${TODO[@]}" | xargs -r -P 8 -I{} sh -c \
  'pkg="$1"; shift; apt-get "$@" download "$pkg" >/dev/null 2>&1 || echo "[install] WARN: could not download $pkg (skipping)"' \
  _ {} "${APT_OPTS[@]}"
log "debs downloaded: $(ls -1 ./*.deb 2>/dev/null | wc -l)"

# ---------- extract .debs ----------
extract_deb() {
  local deb="$1" dest="$2"
  if command -v dpkg-deb >/dev/null 2>&1; then
    dpkg-deb -x "$deb" "$dest"
  else
    # fallback: .deb is an ar archive containing data.tar.*
    python3 - "$deb" "$dest" <<'PYEOF'
import sys, tarfile, io, os
deb, dest = sys.argv[1], sys.argv[2]
data = open(deb, 'rb').read()
assert data[:8] == b'!<arch>\n'
off = 8
while off < len(data):
    hdr = data[off:off+60]
    if len(hdr) < 60: break
    name = hdr[0:16].decode().strip()
    size = int(hdr[48:58].decode().strip())
    body = data[off+60:off+60+size]
    if name.startswith('data.tar'):
        tarfile.open(fileobj=io.BytesIO(body)).extractall(dest)
        break
    off += 60 + size + (size % 2)
PYEOF
  fi
}

log "extracting debs..."
for deb in "$DEBS"/*.deb; do
  extract_deb "$deb" "$VENDOR/root" || log "WARN: extract failed: $deb"
done
# Overlay filesystems can extract read-only dirs; make everything writable.
chmod -R u+w "$VENDOR/root" 2>/dev/null || true

# ---------- Google Chrome (original) ----------
CHROME_DEB="$VENDOR/google-chrome.deb"
if [ ! -s "$CHROME_DEB" ]; then
  log "downloading Google Chrome..."
  curl -fL --retry 3 -o "$CHROME_DEB" \
    https://dl.google.com/linux/direct/google-chrome-stable_current_amd64.deb
fi
mkdir -p "$VENDOR/chrome-root"
extract_deb "$CHROME_DEB" "$VENDOR/chrome-root"
chmod -R u+w "$VENDOR/chrome-root" 2>/dev/null || true
[ -x "$VENDOR/chrome-root/opt/google/chrome/chrome" ] \
  || { echo "[install] ERROR: chrome binary missing after extract" >&2; exit 1; }

# ---------- Mozilla Firefox (original) ----------
FF_TAR="$VENDOR/firefox.tar.xz"
if [ ! -s "$FF_TAR" ]; then
  log "downloading Mozilla Firefox..."
  curl -fL --retry 3 -o "$FF_TAR" \
    "https://download.mozilla.org/?product=firefox-latest-ssl&os=linux64&lang=en-US"
fi
if [ ! -x "$VENDOR/firefox/firefox" ]; then
  tar -xJf "$FF_TAR" -C "$VENDOR"
fi
[ -x "$VENDOR/firefox/firefox" ] \
  || { echo "[install] ERROR: firefox binary missing after extract" >&2; exit 1; }

# ---------- websockify (pip, into vendor) ----------
if [ ! -d "$VENDOR/pylib/websockify" ]; then
  log "installing websockify..."
  python3 -m pip install --quiet --target "$VENDOR/pylib" websockify \
    || python3 -m pip install --quiet --break-system-packages \
         --target "$VENDOR/pylib" websockify
fi

# ---------- Xvfb xkbcomp path patch ----------
# Xvfb hardcodes /usr/bin/xkbcomp. Byte-patch a copy (/usr/bin -> /tmp/bin,
# same length); start.sh symlinks the extracted xkbcomp into /tmp/bin.
if [ -x "$VENDOR/root/usr/bin/Xvfb" ]; then
  cp -f "$VENDOR/root/usr/bin/Xvfb" "$VENDOR/Xvfb-patched"
  python3 - "$VENDOR/Xvfb-patched" <<'PYEOF'
import sys
p = sys.argv[1]
data = open(p, 'rb').read()
patched = data.replace(b'/usr/bin/xkbcomp', b'/tmp/bin/xkbcomp')
open(p, 'wb').write(patched)
print(f"[install] Xvfb patched: {data.count(b'/usr/bin/xkbcomp')} occurrence(s)")
PYEOF
  chmod +x "$VENDOR/Xvfb-patched"
else
  echo "[install] ERROR: Xvfb binary missing" >&2; exit 1
fi

# ---------- env file + browser wrappers ----------
TESSDATA_DIR="$(find "$VENDOR/root/usr/share" -type d -name tessdata 2>/dev/null | head -n1 || true)"
cat > "$VENDOR/env.sh" <<EOF
export DESKTOP_VENDOR="$VENDOR"
export LD_LIBRARY_PATH="$VENDOR/root/usr/lib/x86_64-linux-gnu:$VENDOR/root/lib/x86_64-linux-gnu:$VENDOR/root/usr/lib:$VENDOR/chrome-root/opt/google/chrome:\${LD_LIBRARY_PATH:-}"
export PATH="$VENDOR/bin:$VENDOR/root/usr/bin:\$PATH"
export FONTCONFIG_PATH="$VENDOR/root/etc/fonts"
export XDG_DATA_DIRS="$VENDOR/root/usr/share:\${XDG_DATA_DIRS:-/usr/local/share:/usr/share}"
export XDG_CONFIG_DIRS="$VENDOR/root/etc/xdg:\${XDG_CONFIG_DIRS:-/etc/xdg}"
export PYTHONPATH="$VENDOR/pylib:\${PYTHONPATH:-}"
$( [ -n "$TESSDATA_DIR" ] && echo "export TESSDATA_PREFIX=\"$TESSDATA_DIR\"" )
EOF

cat > "$VENDOR/bin/google-chrome" <<EOF
#!/usr/bin/env bash
source "$VENDOR/env.sh"
exec "$VENDOR/chrome-root/opt/google/chrome/chrome" \\
  --no-sandbox --disable-dev-shm-usage --disable-gpu \\
  --user-data-dir="$VENDOR/home/.config/google-chrome" "\$@"
EOF
cat > "$VENDOR/bin/firefox" <<EOF
#!/usr/bin/env bash
source "$VENDOR/env.sh"
exec "$VENDOR/firefox/firefox" --no-remote \\
  -profile "$VENDOR/home/.mozilla/firefox-profile" "\$@"
EOF
chmod +x "$VENDOR/bin/google-chrome" "$VENDOR/bin/firefox"
mkdir -p "$VENDOR/home/.mozilla/firefox-profile"

# Free disk: drop download caches/archives (re-running install re-downloads).
rm -rf "$DEBS" "$VENDOR/apt" "$CHROME_DEB" "$FF_TAR"
log "done. vendor size: $(du -sh "$VENDOR" | cut -f1)"
source "$VENDOR/env.sh"
"$VENDOR/bin/google-chrome" --version || log "WARN: chrome --version failed"
"$VENDOR/bin/firefox" --version || log "WARN: firefox --version failed"
