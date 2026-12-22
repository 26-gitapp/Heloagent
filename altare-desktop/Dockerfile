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
      pipewire pipewire-pulse pulseaudio-utils ffmpeg sudo \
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
    && rm -rf /var/lib/apt/lists/* \
    && rm -rf /usr/share/icons/Humanity /usr/share/icons/Humanity-Dark \
       /usr/share/icons/ubuntu-mono-dark /usr/share/icons/ubuntu-mono-light \
       /usr/share/icons/LoginIcons \
    && (gtk-update-icon-cache -f /usr/share/icons/hicolor 2>/dev/null || true)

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

# Non-root desktop user: "ubuntu" at uid 1001, the uid Altare forces at
# runtime and the user its session D-Bus runs as. Running the whole
# desktop (Chrome, v2rayN, PipeWire) as that same user removes the
# cross-user D-Bus mismatch that killed audio on Altare (bus owned by
# ubuntu, desktop as uid1001 "desktop", NoReply -> PipeWire died).
# HOME stays /home/desktop so the Altare Data folder setting is unchanged;
# existing files there are re-owned by uid 1001 either way (clean profile
# on first boot after this change is expected/accepted).
RUN (userdel -r ubuntu 2>/dev/null || true) \
    && useradd -M -u 1001 -d /home/desktop -s /bin/bash ubuntu \
    && mkdir -p /home/desktop/Desktop /home/desktop/.config/openbox \
    && chown -R ubuntu:ubuntu /home/desktop \
    && echo 'ubuntu ALL=(ALL) NOPASSWD:ALL' > /etc/sudoers.d/ubuntu \
    && chmod 440 /etc/sudoers.d/ubuntu \
    && su ubuntu -c 'sudo -n true' \
    && echo 'ubuntu:testpass' | chpasswd && passwd -S ubuntu | grep -q ' P ' && echo "passwordless sudo + ubuntu password verified"

COPY docker-entrypoint.sh /usr/local/bin/docker-entrypoint.sh
COPY api.py /usr/local/bin/helo-api.py
COPY tint2rc /usr/local/share/helo/
COPY helo-audio.sh smoke-test.sh /usr/local/bin/
RUN chmod +x /usr/local/bin/docker-entrypoint.sh /usr/local/bin/helo-audio.sh /usr/local/bin/smoke-test.sh

# Build-time smoke test simulating Altare (see smoke-test.sh).
RUN test -f /opt/google/chrome/product_logo_128.png \
    && mkdir -p /home/desktop/Desktop /home/desktop/.cache/gtk-3.0 \
    && printf 'GARBAGE-NOT-A-CACHE' > /home/desktop/.cache/icon-theme.cache \
    && printf 'GARBAGE' > /home/desktop/.cache/gtk-3.0/icon-cache \
    && printf '[Desktop Entry]\nType=Application\nName=Chrome\nExec=true\nIcon=/opt/google/chrome/product_logo_128.png\n' > /home/desktop/Desktop/google-chrome.desktop \
    && printf '[Desktop Entry]\nType=Application\nName=v2rayN\nExec=true\nIcon=/opt/v2rayN/v2rayN.png\n' > /home/desktop/Desktop/v2rayn.desktop \
    && printf '[Desktop Entry]\nType=Application\nName=Files\nExec=true\nIcon=/opt/google/chrome/product_logo_128.png\n' > /home/desktop/Desktop/pcmanfm.desktop \
    && printf '[Desktop Entry]\nType=Application\nName=Terminal\nExec=true\nIcon=/usr/share/icons/hicolor/48x48/apps/xterm-color.png\n' > /home/desktop/Desktop/xterm.desktop \
    && chown -R ubuntu:ubuntu /home/desktop \
    && rm -rf /run/dbus \
    && su ubuntu -c '/usr/local/bin/smoke-test.sh' \
    && rm -rf /home/desktop/.cache /home/desktop/Desktop/*.desktop

USER ubuntu
WORKDIR /home/desktop
EXPOSE 6080

HEALTHCHECK --interval=30s --timeout=5s --start-period=20s \
  CMD curl -fsS "http://127.0.0.1:${PORT:-6080}/vnc.html" >/dev/null || exit 1

ENTRYPOINT ["/usr/local/bin/docker-entrypoint.sh"]
