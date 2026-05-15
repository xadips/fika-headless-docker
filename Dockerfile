FROM ubuntu@sha256:a4453623f2f8319cfff65c43da9be80fe83b1a7ce689579b475867d69495b782

ARG DEBIAN_FRONTEND=noninteractive

ENV TZ=Etc/UTC \
    LANG=en_US.UTF-8 \
    LC_ALL=en_US.UTF-8 \
    WINE_PATH=/wine-tkg \
    PATH=/wine-tkg/bin:$PATH

RUN apt-get update && \
    apt-get install -y --no-install-recommends \
        xvfb xauth dbus-x11 xz-utils locales ca-certificates \
        curl unzip cabextract gosu && \
    ln -fs /usr/share/zoneinfo/$TZ /etc/localtime && \
    echo $TZ > /etc/timezone && \
    locale-gen $LANG && \
    rm -rf /var/lib/apt/lists/*

RUN curl -SL "https://raw.githubusercontent.com/Winetricks/winetricks/81a692e2ee6b311367f18a17a9a61a0ef1c0ad18/src/winetricks" -o /usr/local/bin/winetricks \
    && chmod +x /usr/local/bin/winetricks

RUN mkdir -p "$WINE_PATH" && \
    curl -fsSL "https://github.com/Kron4ek/Wine-Builds/releases/download/11.8/wine-11.8-staging-tkg-amd64-wow64.tar.xz" | \
    tar -xJ --strip-components=1 -C "$WINE_PATH"

COPY --chmod=755 entrypoint.sh /usr/bin/entrypoint.sh
COPY --chmod=755 run-game.sh /usr/bin/run-game.sh
COPY --chmod=755 monitor-logs.sh /usr/bin/monitor-logs.sh

HEALTHCHECK --interval=30s --timeout=10s --start-period=90s --retries=3 \
    CMD test -f /tmp/.ready_to_host && ! test -f /tmp/.requires_user_intervention || exit 1

LABEL org.opencontainers.image.title="fika-headless" \
      org.opencontainers.image.description="Modern wine-tkg container for running a SPT+Fika.Headless client as a dedicated raid host"

ARG BUILD_DATE
RUN echo "$BUILD_DATE" > /etc/build_date

ENTRYPOINT ["/usr/bin/entrypoint.sh"]