# syntax=docker/dockerfile:1
#
# UniFi OS Server as a container image.
#
# Ubiquiti ships UniFi OS Server (UOS) as a self-extracting installer that
# carries an OCI image.  That image is a complete systemd based Debian root
# filesystem in which every stateful service (PostgreSQL, RabbitMQ, MongoDB,
# the console and UniFi Network) runs on the same machine.  We keep the root
# filesystem, but move PostgreSQL and RabbitMQ into their own containers and
# patch the upstream configuration so everything else talks to them.
#
# Stage 1 downloads the installer, verifies it and unpacks the OCI image,
# stage 2 patches the root filesystem, and the final stage is `scratch` with
# nothing but that root filesystem in it.

# ---------------------------------------------------------------------------
# Stage 1 - installer -> unpacked upstream root filesystem
# ---------------------------------------------------------------------------
FROM debian:trixie-slim AS extract

ARG UOS_VERSION
ARG UOS_INSTALLER_URL_AMD64
ARG UOS_INSTALLER_SHA256_AMD64
ARG UOS_INSTALLER_URL_ARM64
ARG UOS_INSTALLER_SHA256_ARM64
ARG TARGETARCH

ENV DEBIAN_FRONTEND=noninteractive

RUN apt-get update \
 && apt-get install -y --no-install-recommends \
        binwalk \
        ca-certificates \
        curl \
        skopeo \
        umoci \
        unzip \
        xz-utils \
 && apt-get clean \
 && rm -rf /var/lib/apt/lists/*

COPY image/extract.sh /usr/local/bin/extract.sh

RUN set -eu; \
    case "${TARGETARCH}" in \
        amd64) platform=linux-x64;   url="${UOS_INSTALLER_URL_AMD64}"; sha="${UOS_INSTALLER_SHA256_AMD64}" ;; \
        arm64) platform=linux-arm64; url="${UOS_INSTALLER_URL_ARM64}"; sha="${UOS_INSTALLER_SHA256_ARM64}" ;; \
        *) echo "unsupported or unknown TARGETARCH '${TARGETARCH}': build with BuildKit (docker buildx / docker build with DOCKER_BUILDKIT=1) or pass --build-arg TARGETARCH=amd64|arm64" >&2; exit 1 ;; \
    esac; \
    chmod 0755 /usr/local/bin/extract.sh; \
    UOS_VERSION="${UOS_VERSION}" \
    UOS_PLATFORM="${platform}" \
    UOS_INSTALLER_URL="${url}" \
    UOS_INSTALLER_SHA256="${sha}" \
    UOS_WORKDIR=/out \
    /usr/local/bin/extract.sh

# ---------------------------------------------------------------------------
# Stage 2 - patch the upstream root filesystem
# ---------------------------------------------------------------------------
FROM debian:trixie-slim AS patch

ARG UOS_VERSION
ARG TARGETARCH

# The platform string upstream expects in FIRMWARE_PLATFORM.
RUN case "${TARGETARCH}" in \
        amd64) echo linux-x64   > /platform ;; \
        arm64) echo linux-arm64 > /platform ;; \
        *) echo "unsupported or unknown TARGETARCH '${TARGETARCH}': build with BuildKit (docker buildx / docker build with DOCKER_BUILDKIT=1) or pass --build-arg TARGETARCH=amd64|arm64" >&2; exit 1 ;; \
    esac

COPY --from=extract /out/bundle/rootfs /out/rootfs
COPY image/patch.sh /out/patch.sh
COPY image/rootfs/ /out/overlay/

RUN set -eu; \
    chmod 0755 /out/patch.sh; \
    UOS_VERSION="${UOS_VERSION}" \
    FIRMWARE_PLATFORM="$(cat /platform)" \
    /out/patch.sh /out/rootfs /out/overlay; \
    rm -rf /out/patch.sh /out/overlay /platform

# ---------------------------------------------------------------------------
# Stage 3 - the image itself
# ---------------------------------------------------------------------------
FROM scratch

ARG UOS_VERSION
ARG TARGETARCH

LABEL org.opencontainers.image.title="unifi-os" \
      org.opencontainers.image.description="UniFi OS Server (console, UniFi Network, embedded MongoDB) with external PostgreSQL 14 and RabbitMQ" \
      org.opencontainers.image.version="${UOS_VERSION}" \
      org.opencontainers.image.url="https://github.com/mietzen/unifi-os-docker" \
      org.opencontainers.image.source="https://github.com/mietzen/unifi-os-docker" \
      org.opencontainers.image.licenses="MIT"

COPY --from=patch /out/rootfs /

# systemd wants to know that it is PID 1 of a container.
ENV container=docker \
    PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin

# Ubiquiti's console UI / nginx, device inform, STUN, discovery, syslog
EXPOSE 443/tcp 8080/tcp 3478/udp 10001/udp 5514/udp

# systemd's own signal to shut down cleanly (SIGRTMIN+3).
STOPSIGNAL SIGRTMIN+3

# Prepares the external PostgreSQL / RabbitMQ wiring, then hands over to
# upstream's entrypoint, which execs /sbin/init.
ENTRYPOINT ["/usr/local/bin/uos-entrypoint"]

# The volumes hold all state; declare them so `docker run` without -v still
# keeps the data out of the container's writable layer.
VOLUME ["/data", "/srv", "/persistent", "/var/lib/unifi"]
