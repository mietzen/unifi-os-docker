#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
#
# Fetch Ubiquiti's UniFi OS Server installer for one architecture, verify its
# SHA-256 and unpack the OCI image that is embedded in the payload.
#
# The installer is an ELF self-extracting archive: a ZIP archive holding
# `image.tar` (an OCI image archive, `uosserver:uosserver`) is appended to the
# executable.  Plain `unzip` reads that archive although the ELF stub sits in
# front of it - it warns about the leading bytes ("... extra bytes at beginning
# or within zipfile (attempting to process anyway)") and exits 1 instead of 0,
# even though the member is written out completely.  We therefore accept rc 0
# and rc 1 and validate the result instead.  The image is imported into a local
# OCI layout with skopeo and unpacked into a plain directory tree with umoci.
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

for tool in skopeo umoci unzip sha256sum; do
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

# ------------------------------------------------------------ extract image ---
# Pull the one member we need straight out of the appended ZIP.  No carving
# tool is involved: the ZIP directory at the end of the installer describes the
# member offsets, so unzip seeks to the right place despite the ELF stub.
log "extracting image.tar from the installer (unzip)"
image_tar="$work/image.tar"
rc=0
unzip -p "$installer" image.tar >"$image_tar" 2>"$work/unzip.log" || rc=$?
case $rc in
    0) ;;
    1)
        # Exit status 1 is unzip's "completed with warnings"; for this
        # self-extracting installer it is the ELF stub in front of the ZIP.
        # unzip -t reports "No errors detected in compressed data" and the
        # extracted tar matches the one the payload carries byte for byte.
        log "unzip exited 1 (expected for the self-extracting installer: $(head -1 "$work/unzip.log"))"
        ;;
    *)
        cat "$work/unzip.log" >&2
        die "unzip failed with exit status $rc"
        ;;
esac
rm -f "$installer"

[ -s "$image_tar" ] || die "unzip produced an empty image.tar"
# image.tar is an OCI image archive, i.e. a tar: check the tar magic before
# handing it to skopeo, so a changed payload layout fails with a clear message.
[ "$(dd if="$image_tar" bs=1 skip=257 count=5 2>/dev/null || true)" = ustar ] \
    || die "extracted image.tar is not a tar archive, the payload layout changed"
log "found image.tar ($(du -h "$image_tar" | cut -f1))"

# The image inside the installer is tagged "uosserver:uosserver"; keep that
# name (umoci splits "<path>:<tag>" at the first colon, so the tag has to be
# passed through verbatim).
oci="$work/oci"
oci_tag="uosserver:uosserver"
log "importing OCI archive with skopeo"
skopeo copy "oci-archive:$image_tar" "oci:$oci:$oci_tag" >"$work/skopeo.log" 2>&1 \
    || { cat "$work/skopeo.log" >&2; die "skopeo copy failed"; }

# Free the (large) archive before unpacking the root filesystem.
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
