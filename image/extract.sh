#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
#
# Fetch Ubiquiti's UniFi OS Server installer for one architecture, verify its
# SHA-256 and unpack the OCI image that is embedded in the payload.
#
# The installer is a self-extracting shell script that carries a ZIP archive
# holding `image.tar` (an OCI image archive, `uosserver:uosserver`).  We carve
# it out with binwalk, import it into a local OCI layout with skopeo, and let
# umoci unpack that layout into a plain directory tree.
#
# Required environment:
#   UOS_VERSION             Upstream UOS version, e.g. 6.0.24 (for logging)
#   UOS_PLATFORM            Upstream platform string: linux-x64 | linux-arm64
#   UOS_INSTALLER_URL       Download URL of the installer for UOS_PLATFORM
#   UOS_INSTALLER_SHA256    Expected SHA-256 of that installer
# Optional environment:
#   UOS_WORKDIR             Scratch dir (default /out).  Everything is written
#                           below it; the result is $UOS_WORKDIR/bundle/rootfs.
#   UOS_INSTALLER_CACHE     If set to a path of an already downloaded installer
#                           it is used instead of downloading (still verified).
set -Eeuo pipefail

log() { printf '[extract] %s\n' "$*" >&2; }
die() { printf '[extract] ERROR: %s\n' "$*" >&2; exit 1; }

: "${UOS_VERSION:?UOS_VERSION is required}"
: "${UOS_PLATFORM:?UOS_PLATFORM is required}"
: "${UOS_INSTALLER_URL:?UOS_INSTALLER_URL is required}"
: "${UOS_INSTALLER_SHA256:?UOS_INSTALLER_SHA256 is required}"
UOS_WORKDIR=${UOS_WORKDIR:-/out}
UOS_INSTALLER_CACHE=${UOS_INSTALLER_CACHE:-}

for tool in binwalk skopeo umoci unzip sha256sum; do
    command -v "$tool" >/dev/null 2>&1 || die "required tool '$tool' is missing"
done

mkdir -p "$UOS_WORKDIR"
work="$UOS_WORKDIR/work"
rm -rf "$work"; mkdir -p "$work"
installer="$work/unifi-os-server-${UOS_PLATFORM}-${UOS_VERSION}"

log "UOS $UOS_VERSION ($UOS_PLATFORM)"

# ---------------------------------------------------------------- download ----
if [ -n "$UOS_INSTALLER_CACHE" ]; then
    [ -r "$UOS_INSTALLER_CACHE" ] || die "UOS_INSTALLER_CACHE is not readable: $UOS_INSTALLER_CACHE"
    log "using cached installer $UOS_INSTALLER_CACHE"
    cp --reflink=auto "$UOS_INSTALLER_CACHE" "$installer"
else
    log "downloading $UOS_INSTALLER_URL"
    curl -fsSL --retry 3 --retry-delay 5 --connect-timeout 30 -o "$installer" "$UOS_INSTALLER_URL"
fi

log "verifying SHA-256"
printf '%s  %s\n' "$UOS_INSTALLER_SHA256" "$installer" | sha256sum -c - \
    || die "installer checksum mismatch, refusing to continue"

# ------------------------------------------------------------- carve image ---
log "carving payload with binwalk (this takes a while, ~750 MB input)"
mkdir -p "$work/bw"
binwalk --run-as=root --extract --directory="$work/bw" "$installer" >"$work/binwalk.log" 2>&1 \
    || die "binwalk failed, see $work/binwalk.log"
rm -f "$installer"

image_tar=$(find "$work/bw" -type f -name image.tar -print -quit 2>/dev/null || true)
[ -n "$image_tar" ] || die "no image.tar found in the installer payload"
[ -s "$image_tar" ] || die "extracted image.tar is empty: $image_tar"
log "found image.tar ($(du -h "$image_tar" | cut -f1))"

# The image inside the installer is tagged "uosserver:uosserver"; keep that
# name (umoci splits "<path>:<tag>" at the first colon, so the tag has to be
# passed through verbatim).
oci="$work/oci"
oci_tag="uosserver:uosserver"
log "importing OCI archive with skopeo"
skopeo copy "oci-archive:$image_tar" "oci:$oci:$oci_tag" >"$work/skopeo.log" 2>&1 \
    || { cat "$work/skopeo.log" >&2; die "skopeo copy failed"; }

# Free the (large) carvings before unpacking the root filesystem.
rm -rf "$work/bw"
rm -f "$image_tar"

# ------------------------------------------------------------------ unpack ---
log "unpacking root filesystem with umoci"
rm -rf "$UOS_WORKDIR/bundle"
umoci unpack --image "$oci:$oci_tag" "$UOS_WORKDIR/bundle" >"$work/umoci.log" 2>&1 \
    || { cat "$work/umoci.log" >&2; die "umoci unpack failed"; }
rm -rf "$oci" "$work"

rootfs="$UOS_WORKDIR/bundle/rootfs"
for path in etc/os-release sbin/init root/uos-entrypoint.sh usr/bin/psql; do
    [ -e "$rootfs/$path" ] || die "unpacked rootfs is incomplete, missing /$path"
done

log "rootfs ready at $rootfs ($(du -sh "$rootfs" | cut -f1))"
