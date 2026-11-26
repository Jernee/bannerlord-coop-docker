# Bannerlord Co-op dedicated server — runtime image (Wine + scripts only).
# The server itself is NOT in this image: the entrypoint downloads it from the
# Co-op team on first start. Do not add it here — the EULA forbids shipping it
# in server images.
FROM debian:bookworm-slim

ARG DEBIAN_FRONTEND=noninteractive
# stable | devel | staging
ARG WINE_BRANCH=stable

RUN dpkg --add-architecture i386 \
 && apt-get update \
 && apt-get install -y --no-install-recommends \
      ca-certificates curl gnupg p7zip-full python3 iproute2 procps tini \
 && mkdir -pm 0755 /etc/apt/keyrings \
 && curl -fsSL https://dl.winehq.org/wine-builds/winehq.key \
      -o /etc/apt/keyrings/winehq-archive.key \
 && curl -fsSL https://dl.winehq.org/wine-builds/debian/dists/bookworm/winehq-bookworm.sources \
      -o /etc/apt/sources.list.d/winehq-bookworm.sources \
 && apt-get update \
 && apt-get install -y --install-recommends "winehq-${WINE_BRANCH}" \
 && apt-get clean \
 && rm -rf /var/lib/apt/lists/*

# Runtime user; the entrypoint remaps it to PUID/PGID so files in ./data are yours on the host.
RUN groupadd --gid 1000 coop \
 && useradd --uid 1000 --gid 1000 --create-home --shell /bin/bash coop

COPY scripts/entrypoint.sh /usr/local/bin/entrypoint.sh
COPY scripts/console       /usr/local/bin/console
COPY scripts/healthcheck   /usr/local/bin/healthcheck
RUN chmod 0755 /usr/local/bin/entrypoint.sh /usr/local/bin/console /usr/local/bin/healthcheck

ENV PUID=1000 PGID=1000 LANG=C.UTF-8
WORKDIR /data
VOLUME ["/data"]

HEALTHCHECK --interval=30s --timeout=5s --retries=3 --start-period=20m CMD ["/usr/local/bin/healthcheck"]
STOPSIGNAL SIGTERM
ENTRYPOINT ["/usr/bin/tini", "--", "/usr/local/bin/entrypoint.sh"]
