FROM ubuntu:24.04@sha256:261d8cb462e9e7dba34577fd5e443220b1d9cc650157958bbab4523a5c5124e2
ENV DEBIAN_FRONTEND=noninteractive
RUN sed -i -e "s/ noble-backports//" -e "s/^Components: .*/Components: main universe/" /etc/apt/sources.list.d/ubuntu.sources && apt-get -o Acquire::By-Hash=false -o Acquire::Retries=2 update && apt-get -o Acquire::Retries=2 install -y --no-install-recommends \
    libgtk-3-0t64 libnss3 libasound2t64 libgbm1 libxss1 libxtst6 libxkbcommon0 \
    libatspi2.0-0t64 libdrm2 libnotify4 libayatana-appindicator3-1 libsecret-1-0 \
    fonts-noto-cjk xauth x11-utils x11-apps xvfb xdotool dbus-x11 openbox \
    python3 python3-pil dpkg-dev ca-certificates pulseaudio pulseaudio-utils x11-xserver-utils && rm -rf /var/lib/apt/lists/*
ENV DISPLAY=:94
USER ubuntu
WORKDIR /home/ubuntu
