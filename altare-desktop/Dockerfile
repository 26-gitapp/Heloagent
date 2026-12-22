# Helo Desktop — original Google Chrome + Mozilla Firefox over noVNC.
# Built for Altare Docker Apps (linux/amd64, one TCP port, HTTPS front).
FROM ubuntu:24.04

ENV DEBIAN_FRONTEND=noninteractive \
    TZ=America/Los_Angeles \
    HOME=/home/desktop \
    DISPLAY=:99 \
    PORT=6080

# Desktop stack + browser runtime libraries + fonts.
RUN apt-get update && apt-get install -y --no-install-recommends \
      ca-certificates curl wget gnupg tzdata xz-utils \
      xvfb openbox x11vnc novnc websockify xterm dbus-x11 x11-utils \
      fonts-noto-core fonts-dejavu-core fonts-liberation \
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

# Original Mozilla Firefox (official tarball from Mozilla, NOT the
# Ubuntu snap transitional package).
RUN set -eux; \
    curl -fsSL -o /tmp/firefox.tar.xz \
      "https://download.mozilla.org/?product=firefox-latest-ssl&os=linux64&lang=en-US"; \
    ls -lh /tmp/firefox.tar.xz; \
    tar -xJf /tmp/firefox.tar.xz -C /opt; \
    rm -f /tmp/firefox.tar.xz; \
    ln -sf /opt/firefox/firefox /usr/local/bin/firefox; \
    /opt/firefox/firefox --version

# Non-root desktop user.
RUN useradd -m -u 1001 -s /bin/bash desktop \
    && mkdir -p /home/desktop/Desktop /home/desktop/.config/openbox \
    && chown -R desktop:desktop /home/desktop

COPY docker-entrypoint.sh /usr/local/bin/docker-entrypoint.sh
RUN chmod +x /usr/local/bin/docker-entrypoint.sh

USER desktop
WORKDIR /home/desktop
EXPOSE 6080

HEALTHCHECK --interval=30s --timeout=5s --start-period=20s \
  CMD curl -fsS "http://127.0.0.1:${PORT:-6080}/vnc.html" >/dev/null || exit 1

ENTRYPOINT ["/usr/local/bin/docker-entrypoint.sh"]
