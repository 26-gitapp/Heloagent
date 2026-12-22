# Helo Desktop — original Google Chrome + v2rayN over noVNC.
# Built for Altare Docker Apps (linux/amd64, one TCP port, HTTPS front).
FROM ubuntu:24.04

ENV DEBIAN_FRONTEND=noninteractive \
    TZ=America/Los_Angeles \
    HOME=/home/desktop \
    DISPLAY=:99 \
    PORT=6080 \
    V2RAYN_VERSION=7.25.6

# Desktop stack + file manager/desktop icons + browser/v2rayN runtime libs.
RUN apt-get update && apt-get install -y --no-install-recommends \
      ca-certificates curl wget gnupg tzdata \
      xvfb openbox x11vnc novnc websockify xterm dbus-x11 x11-utils \
      pcmanfm gvfs adwaita-icon-theme hicolor-icon-theme \
      tint2 wmctrl xdotool scrot xclip tesseract-ocr python3 \
      pulseaudio pulseaudio-utils ffmpeg sudo \
      desktop-file-utils xdg-utils \
      fonts-noto-core fonts-dejavu-core fonts-liberation \
      fontconfig libfontconfig1 libfreetype6 \
      libice6 libsm6 libx11-6 libegl1 libgl1 \
      libgtk-3-0t64 libdbus-glib-1-2 libasound2t64 libx11-xcb1 \
      libxcb-shm0 libxcomposite1 libxcursor1 libxdamage1 libxext6 \
      libxfixes3 libxi6 libxrandr2 libxrender1 libxss1 libxtst6 \
      libnss3 libnspr4 libatk1.0-0t64 libatk-bridge2.0-0t64 \
      libcups2t64 libdrm2 libgbm1 libpango-1.0-0 libcairo2 \
      libatspi2.0-0t64 libxkbcommon0 libxshmfence1 \
    && rm -rf /var/lib/apt/lists/*

# Original Google Chrome (official .deb from Google).
RUN curl -fsSL -o /tmp/google-chrome.deb \
      https://dl.google.com/linux/direct/google-chrome-stable_current_amd64.deb \
    && apt-get update \
    && apt-get install -y --no-install-recommends /tmp/google-chrome.deb \
    && rm -f /tmp/google-chrome.deb \
    && rm -rf /var/lib/apt/lists/* \
    && google-chrome --version

# v2rayN Linux (official 2dust/v2rayN .deb; bundles xray + sing-box cores).
RUN curl -fsSL -o /tmp/v2rayN.deb \
      "https://github.com/2dust/v2rayN/releases/download/${V2RAYN_VERSION}/v2rayN-linux-64.deb" \
    && apt-get update \
    && apt-get install -y --no-install-recommends /tmp/v2rayN.deb \
    && rm -f /tmp/v2rayN.deb \
    && rm -rf /var/lib/apt/lists/* \
    && test -x /opt/v2rayN/v2rayN \
    && test -x /opt/v2rayN/bin/xray/xray \
    && test -x /opt/v2rayN/bin/sing_box/sing-box \
    && echo "v2rayN ${V2RAYN_VERSION} installed"

# Non-root desktop user.
RUN useradd -m -u 1001 -s /bin/bash desktop \
    && mkdir -p /home/desktop/Desktop /home/desktop/.config/openbox \
    && chown -R desktop:desktop /home/desktop \
    && echo 'desktop ALL=(ALL) NOPASSWD:ALL' > /etc/sudoers.d/desktop \
    && chmod 440 /etc/sudoers.d/desktop \
    && su desktop -c 'sudo -n true' \
    && echo 'desktop:testpass' | chpasswd && passwd -S desktop | grep -q ' P ' && echo "passwordless sudo + desktop password verified"

COPY docker-entrypoint.sh /usr/local/bin/docker-entrypoint.sh
COPY api.py /usr/local/bin/helo-api.py
COPY tint2rc pulse.pa /usr/local/share/helo/
RUN chmod +x /usr/local/bin/docker-entrypoint.sh

# Build-time smoke test simulating Altare conditions: stale/corrupt icon
# cache in persistent home, no /run/dbus initially, desktop user + sudo.
# tint2 and PulseAudio must stay up 10s; system bus socket must appear.
RUN test -f /opt/google/chrome/product_logo_128.png \
    && mkdir -p /tmp/xdg-test /home/desktop/Desktop /home/desktop/.cache/gtk-3.0 \
    && chmod 700 /tmp/xdg-test \
    && printf 'GARBAGE-NOT-A-CACHE' > /home/desktop/.cache/icon-theme.cache \
    && printf 'GARBAGE' > /home/desktop/.cache/gtk-3.0/icon-cache \
    && printf '[Desktop Entry]\nType=Application\nName=Chrome\nExec=true\nIcon=/opt/google/chrome/product_logo_128.png\n' > /home/desktop/Desktop/google-chrome.desktop \
    && printf '[Desktop Entry]\nType=Application\nName=v2rayN\nExec=true\nIcon=/opt/v2rayN/v2rayN.png\n' > /home/desktop/Desktop/v2rayn.desktop \
    && printf '[Desktop Entry]\nType=Application\nName=Files\nExec=true\nIcon=/usr/share/icons/hicolor/48x48/apps/pcmanfm.png\n' > /home/desktop/Desktop/pcmanfm.desktop \
    && printf '[Desktop Entry]\nType=Application\nName=Terminal\nExec=true\nIcon=utilities-terminal\n' > /home/desktop/Desktop/xterm.desktop \
    && chown -R desktop:desktop /tmp/xdg-test /home/desktop/Desktop /home/desktop/.cache \
    && rm -rf /run/dbus \
    && su desktop -c ' \
         export HOME=/home/desktop DISPLAY=:98 XDG_RUNTIME_DIR=/tmp/xdg-test \
                PULSE_SERVER=unix:/tmp/xdg-test/pulse/native PULSE_COOKIE=/tmp/xdg-test/pulse/cookie; \
         rm -rf "$HOME/.cache/icon-theme.cache" "$HOME/.cache/gtk-3.0"; \
         find "$HOME/.cache" -maxdepth 2 -name "*icon*cache*" -delete 2>/dev/null; \
         sudo -n mkdir -p /run/dbus /var/lib/dbus; \
         sudo -n chown messagebus:messagebus /run/dbus; \
         sudo -n dbus-uuidgen --ensure=/var/lib/dbus/machine-id; \
         sudo -n dbus-daemon --system --fork || true; \
         test -S /run/dbus/system_bus_socket || { echo "system dbus socket MISSING"; ls -la /run/dbus; exit 1; }; \
         export DBUS_SYSTEM_BUS_ADDRESS="unix:path=/run/dbus/system_bus_socket"; \
         DBUS_SESSION_BUS_ADDRESS="$(dbus-daemon --session --fork --print-address)"; export DBUS_SESSION_BUS_ADDRESS; \
         mkdir -p /tmp/xdg-test/pulse; chmod 700 /tmp/xdg-test/pulse; \
         Xvfb :98 -screen 0 1280x800x24 -nolisten tcp & XVFB=$!; sleep 2; \
         tint2 -c /usr/local/share/helo/tint2rc >/tmp/tint2-test.log 2>&1 & TINT=$!; \
         bash -n /usr/local/bin/docker-entrypoint.sh && pulseaudio -n -F /usr/local/share/helo/pulse.pa --exit-idle-time=-1 \
           --disallow-exit --daemonize=no --log-target=stderr >/tmp/pulse-test.log 2>&1 & PULSE=$!; \
         sleep 10; \
         kill -0 $TINT || { echo "tint2 DIED"; cat /tmp/tint2-test.log; exit 1; }; \
         kill -0 $PULSE || { echo "pulseaudio DIED"; cat /tmp/pulse-test.log; exit 1; }; \
         pactl info >/dev/null || { echo "pactl FAILED"; cat /tmp/pulse-test.log; exit 1; }; \
         pactl list short sinks | grep -q helo || { echo "null sink missing"; cat /tmp/pulse-test.log; exit 1; }; \
         HASH="$(openssl passwd -6 1234)"; sudo -n usermod -p "$HASH" desktop; \
         sudo -n python3 -c "import crypt,subprocess,sys; s=subprocess.check_output([\"getent\",\"shadow\",\"desktop\"]).decode().split(\":\")[1]; sys.exit(0 if crypt.crypt(\"1234\",s)==s else 1)" || { echo "weak sudo password FAILED"; exit 1; }; \
         echo "smoke test OK: tint2+pulse alive 10s, system dbus, helo sink, weak sudo password"; \
         kill $TINT $PULSE $XVFB 2>/dev/null; true' \
    && rm -rf /tmp/xdg-test /home/desktop/.cache

USER desktop
WORKDIR /home/desktop
EXPOSE 6080

HEALTHCHECK --interval=30s --timeout=5s --start-period=20s \
  CMD curl -fsS "http://127.0.0.1:${PORT:-6080}/vnc.html" >/dev/null || exit 1

ENTRYPOINT ["/usr/local/bin/docker-entrypoint.sh"]
