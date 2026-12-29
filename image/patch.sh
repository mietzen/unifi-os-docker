#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
#
# Turn an unpacked upstream UniFi OS Server root filesystem into the root
# filesystem of the `mietzen/unifi-os` container image:
#
#   * point the console and the apps at an *external* PostgreSQL 14 server
#   * keep UniFi Network's data (including the embedded MongoDB) in /var/lib/unifi
#   * drop the embedded PostgreSQL *servers* (the client tools of both majors
#     stay, the wrapper prefers the newer one), RabbitMQ and Erlang
#   * grant the services schema-level rights in the databases they create
#     themselves (PostgreSQL 15 dropped CREATE on schema public for PUBLIC)
#   * mask the units that do nothing in a container (snmpd, smartmontools,
#     networkd-dispatcher, apt-daily*, dpkg-db-backup*, fstrim*) and remove the
#     one tmpfs mount that would otherwise need CAP_SYS_ADMIN
#   * install our overlay (entrypoint, PostgreSQL shims, systemd stubs, the
#     template of the stub that replaces unifi-mongodb.service when an external
#     MongoDB is configured, ...)
#
# Every step asserts the state it expects, so a new upstream release makes the
# build fail loudly instead of producing a subtly broken image.  The script is
# re-runnable: steps that are already applied are skipped.
#
# Usage: patch.sh <rootfs> [overlay-dir]
#   <rootfs>       directory holding the unpacked upstream root filesystem
#   [overlay-dir]  directory with our own files (image/rootfs in the repo)
#
# Environment (required when [overlay-dir] is given):
#   UOS_VERSION         upstream UOS version, e.g. 6.0.24
#   FIRMWARE_PLATFORM   linux-x64 | linux-arm64
set -Eeuo pipefail

log() { printf '[patch] %s\n' "$*" >&2; }
warn() { printf '[patch] WARNING: %s\n' "$*" >&2; }
die() { printf '[patch] ERROR: %s\n' "$*" >&2; exit 1; }

[ $# -ge 1 ] || die "usage: patch.sh <rootfs> [overlay-dir]"
ROOTFS=${1%/}
[ -d "$ROOTFS" ] || die "not a directory: $ROOTFS"
ROOTFS=$(cd "$ROOTFS" && pwd)
[ "$ROOTFS" != "/" ] || die "refusing to patch /"

OVERLAY=${2:-}
if [ -n "$OVERLAY" ]; then
    [ -d "$OVERLAY" ] || die "not a directory: $OVERLAY"
    OVERLAY=$(cd "$OVERLAY" && pwd)
fi

# --------------------------------------------------------------- helpers -----

# Absolute path of a path inside the root filesystem.
p() { printf '%s/%s' "$ROOTFS" "${1#/}"; }

have() { [ -e "$(p "$1")" ] || [ -L "$(p "$1")" ]; }

# Numeric uid/gid as defined *inside* the rootfs (the build host's user
# database is irrelevant here).
rootfs_uid() { awk -F: -v n="$1" '$1 == n { print $3; exit }' "$ROOTFS/etc/passwd"; }
rootfs_gid() { awk -F: -v n="$1" '$1 == n { print $3; exit }' "$ROOTFS/etc/group"; }
rootfs_owner() {
    local user=$1 uid gid
    uid=$(rootfs_uid "$user"); gid=$(rootfs_gid "$user")
    [ -n "$uid" ] && [ -n "$gid" ] || die "user '$user' does not exist in the rootfs"
    printf '%s:%s' "$uid" "$gid"
}

need_file() {
    have "$1" || die "expected /${1#/} in the upstream rootfs"
    [ -f "$(p "$1")" ] || die "expected /${1#/} to be a regular file"
}

need_dir() {
    [ -d "$(p "$1")" ] || die "expected /${1#/} to be a directory"
}

need_gone() {
    if have "$1"; then die "/${1#/} should have been removed"; fi
}

# Replace a line in a file and assert the replacement took effect.
set_line() {
    local file=$1 key=$2 value=$3
    need_file "$file"
    sed -i -E "s|^${key}=.*|${key}=${value}|" "$(p "$file")"
    grep -qxF "${key}=${value}" "$(p "$file")" \
        || die "failed to set ${key}=${value} in /${file#/}"
}

# ---------------------------------------------------------------------------
# 0. Sanity: is this really the UniFi OS Server root filesystem?
# ---------------------------------------------------------------------------
for path in etc/os-release sbin/init root/uos-entrypoint.sh \
            etc/default/unifi-core_advanced etc/default/unifi \
            usr/lib/systemd/system/unifi-core.service usr/bin/mongod \
            usr/lib/systemd/system/unifi-mongodb.service; do
    have "$path" || die "/$path not found, this does not look like a UOS rootfs"
done
need_file /root/uos-entrypoint.sh
need_file /usr/bin/mongod
# The embedded MongoDB is the default of this image, and our entrypoint replaces
# its unit with a stub only when an external MongoDB is configured - so the
# upstream unit has to be here.
need_file /usr/lib/systemd/system/unifi-mongodb.service
# unifi.service has a hard Requires=/After=unifi-mongodb.service drop-in.  It is
# the reason the unit is stubbed instead of masked; without it the stub is
# merely harmless, so this is a note and not a build failure.
have /usr/lib/systemd/system/unifi.service.d/unifi-mongodb.conf \
    || warn "unifi.service has no unifi-mongodb.conf drop-in any more, the unifi-mongodb.service stub may be unnecessary"
log "patching $ROOTFS"

# ---------------------------------------------------------------------------
# 1. Console discovery client must not talk to the Docker host
#
# /etc/default/unifi-core_advanced ships NODE_CONFIG with a discovery client
# URL of http://host.docker.internal:11002, which only exists for Docker
# Desktop.  Inside a plain bridge network the name does not resolve.
# ---------------------------------------------------------------------------
ADVANCED=/etc/default/unifi-core_advanced
need_file "$ADVANCED"
if grep -q 'host\.docker\.internal' "$(p "$ADVANCED")"; then
    sed -i 's|host\.docker\.internal|localhost|g' "$(p "$ADVANCED")"
fi
if grep -q 'host\.docker\.internal' "$(p "$ADVANCED")"; then
    die "failed to rewrite host.docker.internal in /$ADVANCED"
fi
grep -q 'NODE_CONFIG=' "$(p "$ADVANCED")" || die "NODE_CONFIG missing in /$ADVANCED"
grep -q 'discoveryClientUrl' "$(p "$ADVANCED")" || die "discoveryClientUrl missing in /$ADVANCED"
grep -q 'localhost:11002' "$(p "$ADVANCED")" || die "unexpected discovery client URL in /$ADVANCED"

# ---------------------------------------------------------------------------
# 2. UniFi Network data directory -> /var/lib/unifi
#
# Upstream keeps everything below /data/unifi and symlinks /usr/lib/unifi/data
# there.  We use the conventional /var/lib/unifi so the volume layout matches
# what people expect from a UniFi Network container, and because the embedded
# MongoDB data directory lives inside it (/var/lib/unifi/db).
# ---------------------------------------------------------------------------
set_line /etc/default/unifi UNIFI_DATA_DIR /var/lib/unifi
set_line /etc/default/unifi UNIFI_MONGODB_DATA_DIR /var/lib/unifi/db
grep -qE '^UNIFI_MONGODB_LOG_DIR=' "$(p /etc/default/unifi)" || die "UNIFI_MONGODB_LOG_DIR missing in /etc/default/unifi"
grep -qE '^UNIFI_MONGODB_RUN_DIR=' "$(p /etc/default/unifi)" || die "UNIFI_MONGODB_RUN_DIR missing in /etc/default/unifi"

rm -rf "$(p /usr/lib/unifi/data)"
ln -s /var/lib/unifi "$(p /usr/lib/unifi/data)"
[ "$(readlink "$(p /usr/lib/unifi/data)")" = "/var/lib/unifi" ] \
    || die "/usr/lib/unifi/data does not point at /var/lib/unifi"

# The volume can not be created at run time if the symlink target is missing
# from the image, so ship an empty, correctly owned directory.
UNIFI_OWNER=$(rootfs_owner unifi)
mkdir -p "$(p /var/lib/unifi)/db"
chown "$UNIFI_OWNER" "$(p /var/lib/unifi)" "$(p /var/lib/unifi)/db"
chmod 0755 "$(p /var/lib/unifi)" "$(p /var/lib/unifi)/db"

# unifi.service already reads the per-install overrides from the volume.
grep -q '^EnvironmentFile=-/var/lib/unifi/env-overrides' \
    "$(p /usr/lib/systemd/system/unifi.service)" \
    || die "unifi.service no longer reads /var/lib/unifi/env-overrides"

# ---------------------------------------------------------------------------
# 3. Drop the embedded PostgreSQL *server*, RabbitMQ and Erlang
#
# Those services are external containers now.  The PostgreSQL client programs
# and the embedded MongoDB stay.
#
# The payload carries two PostgreSQL majors: the 14 the UOS apps talk to and
# the embedded server (16 in 6.0.24).  The embedded one is derived from the
# payload instead of being hardcoded, so a re-release or the arm64 build with a
# different server major still builds.  14 is the version we target (ulp-go's
# SQL breaks on 15+, see docs/adr/0003-postgresql-versions.md) and is asserted
# at the end.
#
# Of the embedded major only the client tools stay: a newer pg_dump/pg_restore
# talks to an older server, an older one refuses a newer server, so the wrapper
# in /usr/local/bin prefers the highest major it finds and falls back to 14.
# The server binaries, the loadable modules and the share tree of the embedded
# major go.
# ---------------------------------------------------------------------------
PG_TARGET_MAJOR=14
[ -d "$(p "/usr/lib/postgresql/${PG_TARGET_MAJOR}")" ] \
    || die "the payload has no PostgreSQL ${PG_TARGET_MAJOR}, refusing to guess the client version"

# The client programs every kept PostgreSQL tree has to have, and the server
# side programs that are dropped from it.  The two lists partition the payload's
# bin/ directory: after the server programs are gone nothing else may be left.
PG_CLIENT_BINS="psql createdb createuser dropdb dropuser pg_dump pg_restore
                pg_isready pg_dumpall pg_config"
PG_SERVER_BINS="postgres postmaster initdb pg_ctl pg_upgrade pg_resetwal
                pg_checksums pg_controldata pg_rewind pg_basebackup pg_receivewal
                pg_recvlogical pg_waldump pg_verifybackup pg_amcheck pg_test_fsync
                pg_test_timing pgbench clusterdb reindexdb vacuumdb vacuumlo
                oid2name pg_archivecleanup"

embedded_pg=
for dir in "$(p /usr/lib/postgresql)"/*; do
    [ -d "$dir" ] || continue
    major=${dir##*/}
    [ "$major" = "$PG_TARGET_MAJOR" ] && continue
    [ -z "$embedded_pg" ] || die "more than one embedded PostgreSQL version: $embedded_pg and $major"
    embedded_pg=$major
done
if [ -z "$embedded_pg" ]; then
    # Nothing to delete: either this tree was patched before (the getty mask of
    # step 4 is written in both modes, so it is a reliable marker whether or
    # not an overlay was used), or the payload ships no embedded server at all.
    # The "no unexpected version is left" assertion below still applies.
    [ -L "$(p /etc/systemd/system/getty@tty1.service)" ] \
        || die "no embedded PostgreSQL server found in /usr/lib/postgresql and no trace of an earlier patch run - is this really a UniFi OS Server payload?"
    log "no embedded PostgreSQL server left, nothing to delete"
else
    log "embedded PostgreSQL server: $embedded_pg (keeping its client tools, dropping the server)"
fi

for path in usr/lib/rabbitmq usr/lib/erlang etc/rabbitmq var/lib/rabbitmq; do
    rm -rf "$(p "$path")"
    need_gone "$path"
done
if [ -n "$embedded_pg" ]; then
    # The server programs of the embedded major, its loadable modules (plpgsql,
    # the contrib extensions, the LLVM JIT bitcode) and its share tree (the
    # bootstrap catalog, the extension SQL, the timezone data) only exist for a
    # server that is not in the image any more.
    for bin in $PG_SERVER_BINS; do
        rm -f "$(p "/usr/lib/postgresql/${embedded_pg}/bin/$bin")"
        need_gone "/usr/lib/postgresql/${embedded_pg}/bin/$bin"
    done
    for path in "usr/lib/postgresql/${embedded_pg}/lib" "usr/share/postgresql/${embedded_pg}"; do
        rm -rf "$(p "$path")"
        need_gone "$path"
    done
fi
for bin in "$ROOTFS"/usr/sbin/rabbitmq* \
           "$ROOTFS"/usr/sbin/uos-rabbitmq-gen-certs-wrapper \
           "$ROOTFS"/usr/bin/epmd; do
    [ -e "$bin" ] || [ -L "$bin" ] || continue
    rm -f "$bin"
    [ ! -e "$bin" ] || die "failed to remove $bin"
done

# Their unit files, drop-ins and enablement links.  The units are replaced by
# the stubs in the overlay below.
rm -rf "$(p /usr/lib/systemd/system/rabbitmq-server.service.d)" \
       "$(p /etc/systemd/system/rabbitmq-server.service.d)" \
       "$(p /usr/lib/systemd/system/epmd.service.d)"
rm -f "$(p /usr/lib/systemd/system/epmd.service)" \
      "$(p /usr/lib/systemd/system/epmd.socket)" \
      "$(p /etc/systemd/system/multi-user.target.wants/epmd.service)" \
      "$(p /etc/systemd/system/sockets.target.wants/epmd.socket)" \
      "$(p /var/lib/systemd/deb-systemd-helper-enabled)/multi-user.target.wants/epmd.service" \
      "$(p /var/lib/systemd/deb-systemd-helper-enabled)/sockets.target.wants/epmd.socket" \
      "$(p /var/lib/systemd/deb-systemd-helper-enabled)/epmd.socket.dsh-also" \
      "$(p /var/lib/systemd/deb-systemd-helper-enabled)/epmd.service.dsh-also"

# No local PostgreSQL clusters were shipped, make sure it stays that way and
# that nothing can create one later.
if [ -d "$(p /etc/postgresql)" ] && [ -n "$(ls -A "$(p /etc/postgresql)")" ]; then
    die "/etc/postgresql is not empty, refusing to guess which cluster to drop"
fi
# /sbin is a symlink to usr/sbin, both spellings are the same file.
rm -f "$(p /sbin/pg-cluster-setup)" "$(p /sbin/pg-cluster-upgrade)"
need_gone /usr/sbin/pg-cluster-setup
need_gone /usr/sbin/pg-cluster-upgrade

# Without a server the (empty) cluster config directory is dead weight and
# would only give pg_lsclusters/pg_conftool something to trip over.  The empty
# /var/lib/postgresql stays: it is the postgres role's home directory from
# /etc/passwd, not cluster state.
rmdir "$(p /etc/postgresql)" 2>/dev/null || true

# The PostgreSQL 14 *server* goes as well - UOS keeps the client programs in
# the same directory and the server would let a migrated volume be upgraded to
# a version UniFi Network can not use.
for bin in $PG_SERVER_BINS; do
    rm -f "$(p "/usr/lib/postgresql/${PG_TARGET_MAJOR}/bin/$bin")"
    need_gone "/usr/lib/postgresql/${PG_TARGET_MAJOR}/bin/$bin"
done

# The PostgreSQL 14 client programs are what our shims wrap (plus pg_isready
# for the start-up probe, pg_dumpall for console dumps and pg_config).
for bin in $PG_CLIENT_BINS; do
    [ -x "$(p "/usr/lib/postgresql/${PG_TARGET_MAJOR}/bin/$bin")" ] \
        || die "/usr/lib/postgresql/${PG_TARGET_MAJOR}/bin/$bin missing, PostgreSQL ${PG_TARGET_MAJOR} client tools are required"
done
for bin in psql createdb createuser dropdb dropuser pg_dump pg_restore; do
    [ -e "$(p "/usr/bin/$bin")" ] || die "/usr/bin/$bin missing"
done

# /usr/bin carries one pg_wrapper symlink per client program.  Every one whose
# program was deleted above would only print "pg_wrapper: <name> was not found
# in /usr/lib/postgresql/14/bin", so prune everything that is not part of the
# set we keep.  The cluster management programs go as well: there is no local
# cluster to create, upgrade or control.
PG_KEEP_CLIENTS="psql createdb createuser dropdb dropuser pg_dump pg_restore pg_isready pg_dumpall"
PG_PRUNED_CLIENTS="pg_basebackup pg_receivewal pg_receivexlog pg_recvlogical
                   pg_archivecleanup pgbench clusterdb reindexdb vacuumdb vacuumlo
                   createlang droplang"
for entry in "$(p /usr/bin)"/*; do
    [ -L "$entry" ] || continue
    case $(readlink "$entry") in
        *pg_wrapper) ;;
        *) continue ;;
    esac
    name=${entry##*/}
    case " $PG_KEEP_CLIENTS " in
        *" $name "*) continue ;;
    esac
    rm -f "$entry"
    if [ -e "$entry" ] || [ -L "$entry" ]; then die "failed to remove /usr/bin/$name"; fi
done
for bin in $PG_PRUNED_CLIENTS; do
    need_gone "/usr/bin/$bin"
done
for bin in pg_ctlcluster pg_createcluster pg_upgradecluster; do
    rm -f "$(p "/usr/bin/$bin")"
    need_gone "/usr/bin/$bin"
done
for bin in $PG_KEEP_CLIENTS pg_config; do
    [ -e "$(p "/usr/bin/$bin")" ] || die "/usr/bin/$bin was removed but is still needed"
done
for entry in "$(p /usr/bin)"/*; do
    [ -L "$entry" ] || continue
    case $(readlink "$entry") in
        *pg_wrapper)
            case " $PG_KEEP_CLIENTS " in
                *" ${entry##*/} "*) ;;
                *) die "/usr/bin/${entry##*/} still points at pg_wrapper but its program is gone" ;;
            esac
            ;;
    esac
done
need_file /usr/bin/mongod

# The goapp services (ulp-go, ucs-agent, unifi-directory, unifi-identity-update)
# create their databases themselves when they start: `sudo -u postgres createdb
# <db>` (so the database belongs to the postgres superuser, not to the service)
# followed by psql_grant(), which only runs GRANT ALL PRIVILEGES ON DATABASE.  On
# PostgreSQL 14 that is enough because PUBLIC may create in schema public; 15
# removed that, and the service then fails with "permission denied for schema
# public".  Give psql_grant() the schema grant as well - in the database it is
# granting on, so the SQL has to run with -d instead of in the "postgres"
# database the sudo call defaulted to.  Harmless on 14.
psql_grant_patched=0
for ext in "$(p /usr/lib)"/*/scripts/unifi-goapp-mgnt-extension.sh; do
    [ -f "$ext" ] || continue
    psql_grant_patched=$((psql_grant_patched + 1))
    if ! grep -qF 'grant all privileges on schema public to "${user}";' "$ext"; then
        sed -i -E '/^psql_grant\(\) \{/,/^\}/{
            s|^([[:space:]]*sudo -u postgres "psql") <<EOF$|\1 -d "${db}" <<EOF|
            s|^grant all privileges on database .*$|&\ngrant all privileges on schema public to "${user}";|
        }' "$ext"
    fi
    grep -qF 'sudo -u postgres "psql" -d "${db}" <<EOF' "$ext" \
        || die "failed to run psql_grant in the target database in /${ext#"$ROOTFS"/}"
    grep -qF 'grant all privileges on schema public to "${user}";' "$ext" \
        || die "failed to add the schema grant to psql_grant in /${ext#"$ROOTFS"/}"
    bash -n "$ext" || die "psql_grant patch broke the shell syntax of /${ext#"$ROOTFS"/}"
done
[ "$psql_grant_patched" -gt 0 ] \
    || die "no /usr/lib/*/scripts/unifi-goapp-mgnt-extension.sh found, the goapp schema grants could not be patched"

# getty is wanted by the upstream image; a container has no console.
ln -sfn /dev/null "$(p /etc/systemd/system/getty@tty1.service)"

# ---------------------------------------------------------------------------
# 4. Prune: units a container can not use, and the last privileged operation
#
# All of these units start at boot without doing anything useful here: snmpd
# binds UDP 161 although the configuration file its drop-in points at is not
# part of the image, networkd-dispatcher waits for a systemd-networkd that is
# not active, smartmontools is skipped on a VM (it only starts when it detects
# no virtual machine), and the apt/dpkg/fstrim timers belong to a distribution
# that is not updated in place inside a container.  They are masked exactly
# like getty@tty1: an /etc/systemd/system/<unit> symlink to /dev/null, with the
# *.wants links that pull them in removed.
#
# cron (three UOS jobs), journald, dbus, logind, the audit units
# (unifi-audit-protect/cleanup, audit-shipper.socket, fluent-bit-audit) and
# every unifi-* unit stay.
# ---------------------------------------------------------------------------
MASK_UNITS="snmpd.service networkd-dispatcher.service smartmontools.service
            apt-daily.timer apt-daily.service apt-daily-upgrade.timer
            apt-daily-upgrade.service dpkg-db-backup.timer dpkg-db-backup.service
            fstrim.timer fstrim.service"
MASK_WANTS_LINKS="multi-user.target.wants/snmpd.service
                  multi-user.target.wants/networkd-dispatcher.service
                  multi-user.target.wants/smartmontools.service
                  timers.target.wants/apt-daily.timer
                  timers.target.wants/apt-daily-upgrade.timer
                  timers.target.wants/dpkg-db-backup.timer
                  timers.target.wants/fstrim.timer"

for unit in $MASK_UNITS; do
    have "usr/lib/systemd/system/$unit" \
        || die "expected /usr/lib/systemd/system/$unit in the upstream rootfs"
    ln -sfn /dev/null "$(p "/etc/systemd/system/$unit")"
    [ "$(readlink "$(p "/etc/systemd/system/$unit")")" = /dev/null ] \
        || die "/etc/systemd/system/$unit is not masked"
done
for link in $MASK_WANTS_LINKS; do
    rm -f "$(p "/etc/systemd/system/$link")"
    need_gone "/etc/systemd/system/$link"
done
# smartd.service is only an alias for smartmontools.service in this payload.
MASK_ALIASES="smartd.service"
for unit in $MASK_ALIASES; do
    rm -f "$(p "/etc/systemd/system/$unit")"
    need_gone "/etc/systemd/system/$unit"
done
# The list above is what this payload ships.  Make sure no other *.wants link
# (in /etc or in the vendor tree) still pulls in one of the masked units: a new
# upstream release that enables one of them somewhere else must fail the build
# instead of quietly keeping the unit around.
for unit in $MASK_UNITS; do
    leftover=$(find "$(p /etc/systemd/system)" "$(p /usr/lib/systemd/system)" \
        -mindepth 2 -maxdepth 2 -path '*.wants/*' -name "$unit" -print 2>/dev/null)
    [ -z "$leftover" ] \
        || die "these links still pull in the masked unit $unit: $leftover"
done
# deb-systemd-helper remembers which units were enabled; drop its state for the
# masked ones so a package reinstall can not enable them again.
DSH_ENABLED=/var/lib/systemd/deb-systemd-helper-enabled
if [ -d "$(p "$DSH_ENABLED")" ]; then
    dsh_patterns=()
    for unit in $MASK_UNITS $MASK_ALIASES; do
        dsh_patterns+=(-o -name "$unit*")
    done
    unset 'dsh_patterns[0]'
    find "$(p "$DSH_ENABLED")" -depth \( "${dsh_patterns[@]}" \) -exec rm -rf {} +
    leftover=$(find "$(p "$DSH_ENABLED")" \( "${dsh_patterns[@]}" \) -print)
    [ -z "$leftover" ] \
        || die "deb-systemd-helper still has enablement state for masked units: $leftover"
fi

# unifi.service mounts a 64 MB tmpfs on /var/opt/unifi/tmp (mount_tmpfs_dir in
# unifi-network-service-helper) before the Network application starts.  That
# mount is the only reason this image would ever need CAP_SYS_ADMIN for the
# application itself, and nothing depends on /var/opt/unifi/tmp being a tmpfs:
# the helper creates the directory right before mounting over it (mkdir -p and
# chown a few lines above the mount), so without the mount it simply stays a
# plain directory on the container root filesystem.  The mount line, and only
# that line, is commented out; unmount_tmpfs_dir() in the cleanup path already
# checks is_mountpoint and is a no-op then.
NET_HELPER=/usr/sbin/unifi-network-service-helper
need_file "$NET_HELPER"
if grep -qE '^[[:space:]]*mount -t tmpfs' "$(p "$NET_HELPER")"; then
    sed -i -E \
        's|^([[:space:]]*)mount -t tmpfs .*|\1# uos-docker: tmpfs mount disabled, the plain directory is used|' \
        "$(p "$NET_HELPER")"
fi
if grep -qE '^[[:space:]]*mount -t tmpfs' "$(p "$NET_HELPER")"; then
    die "failed to disable the tmpfs mount in $NET_HELPER"
fi
# The sed above only fires when its anchor matches.  Without this marker the
# helper was rephrased upstream and the image would silently need CAP_SYS_ADMIN
# again, so insist on our comment being there (it stays on a re-run, when the
# mount line is already a comment).
grep -qF 'uos-docker: tmpfs mount disabled' "$(p "$NET_HELPER")" \
    || die "no 'uos-docker: tmpfs mount disabled' marker in $NET_HELPER: the tmpfs mount line changed upstream, refusing to build an image that needs CAP_SYS_ADMIN"
grep -qE '^[[:space:]]*mkdir -p "\$TMPFS_DIR"' "$(p "$NET_HELPER")" \
    || die "$NET_HELPER no longer creates \$TMPFS_DIR, /var/opt/unifi/tmp would be missing"

# ---------------------------------------------------------------------------
# 5. timedatectl: answer the NTP questions, forward everything else
#
# unifi-core polls `timedatectl show --property=NTPSynchronized` and refuses
# logins while it reports "no".  A container has no NTP daemon of its own.
# The real binary is kept as /usr/bin/timedatectl.real, the wrapper itself
# comes from the overlay.
# ---------------------------------------------------------------------------
REAL_TIMEDATECTL=/usr/bin/timedatectl.real
if have /usr/bin/timedatectl && \
   ! grep -q 'UOS_DOCKER_TIMEDATECTL_WRAPPER' "$(p /usr/bin/timedatectl)"; then
    mv -f "$(p /usr/bin/timedatectl)" "$(p "$REAL_TIMEDATECTL")"
fi
[ -x "$(p "$REAL_TIMEDATECTL")" ] || die "/$REAL_TIMEDATECTL missing"

# ---------------------------------------------------------------------------
# 6. Overlay: our own files
# ---------------------------------------------------------------------------
STUB_UNITS="postgresql.service postgresql@14-main.service postgresql@14-apps.service
            postgresql-cluster@14-main.service postgresql-cluster@14-apps.service
            postgresql-cluster-14-main-upgrade.service rabbitmq-server.service"

if [ -n "$OVERLAY" ]; then
    : "${UOS_VERSION:?UOS_VERSION is required to patch an overlay}"
    : "${FIRMWARE_PLATFORM:?FIRMWARE_PLATFORM is required to patch an overlay}"
    case $FIRMWARE_PLATFORM in
        linux-x64|linux-arm64) ;;
        *) die "FIRMWARE_PLATFORM must be linux-x64 or linux-arm64, got '$FIRMWARE_PLATFORM'" ;;
    esac

    log "installing overlay from $OVERLAY"
    cp -a "$OVERLAY/." "$ROOTFS/"

    # Scripts
    for f in usr/local/bin/uos-entrypoint usr/local/bin/pg-wrapper usr/bin/timedatectl; do
        need_file "$f"
        chown 0:0 "$(p "$f")"
        chmod 0755 "$(p "$f")"
    done

    # PostgreSQL shims: one implementation, seven names.
    for name in psql createdb createuser dropdb dropuser pg_dump pg_restore; do
        ln -sfn pg-wrapper "$(p "/usr/local/bin/$name")"
        [ "$(readlink "$(p "/usr/local/bin/$name")")" = "pg-wrapper" ] \
            || die "/usr/local/bin/$name is not a symlink to pg-wrapper"
    done

    # sudoers drop-in (sudo refuses anything world readable)
    chown 0:0 "$(p /etc/sudoers.d/90-uos-postgres)"
    chmod 0440 "$(p /etc/sudoers.d/90-uos-postgres)"

    # systemd stubs
    for unit in $STUB_UNITS; do
        need_file "etc/systemd/system/$unit"
        chown 0:0 "$(p "etc/systemd/system/$unit")"
        chmod 0644 "$(p "etc/systemd/system/$unit")"
    done

    # Template for the stub our entrypoint installs as
    # /etc/systemd/system/unifi-mongodb.service when an external MongoDB is
    # configured (EXTERNAL_MONGODB_URL or the console toggle).  It is a
    # template and not an installed unit: the embedded mongod stays the default.
    MONGO_STUB_TEMPLATE=usr/local/share/uos-docker/unifi-mongodb.service
    need_file "$MONGO_STUB_TEMPLATE"
    chown 0:0 "$(p "$MONGO_STUB_TEMPLATE")"
    chmod 0644 "$(p "$MONGO_STUB_TEMPLATE")"

    # Build metadata read by our entrypoint.  Kept free of secrets, it only
    # carries the identity that upstream's entrypoint expects in the
    # environment.
    APP_MODEL=${APP_MODEL:-UOSSERVER}
    PRODUCT_NAME=${PRODUCT_NAME:-UniFi OS Server}
    cat >"$(p /etc/uos-docker.env)" <<EOF
# Generated by image/patch.sh at image build time.
FIRMWARE_PLATFORM=${FIRMWARE_PLATFORM}
APP_VERSION=${UOS_VERSION}
APP_MODEL=${APP_MODEL}
PRODUCT_NAME="${PRODUCT_NAME}"
EOF
    chown 0:0 "$(p /etc/uos-docker.env)"
    chmod 0644 "$(p /etc/uos-docker.env)"
else
    log "no overlay given, only upstream patches applied"
fi

# ---------------------------------------------------------------------------
# 7. Final verification
# ---------------------------------------------------------------------------
if [ -n "$OVERLAY" ]; then
    for unit in $STUB_UNITS; do
        need_file "etc/systemd/system/$unit"
    done
    need_file /usr/local/bin/uos-entrypoint
    need_file /usr/local/bin/pg-wrapper
    for name in psql createdb createuser dropdb dropuser pg_dump pg_restore; do
        [ -L "$(p "/usr/local/bin/$name")" ] || die "/usr/local/bin/$name missing"
    done
    need_file /etc/sudoers.d/90-uos-postgres
    need_file /etc/uos-docker.env
    need_file /usr/local/share/uos-docker/unifi-mongodb.service
    grep -q 'UOS_DOCKER_TIMEDATECTL_WRAPPER' "$(p /usr/bin/timedatectl)" \
        || die "/usr/bin/timedatectl is not our wrapper"
    grep -q '^FIRMWARE_PLATFORM=' "$(p /etc/uos-docker.env)" \
        || die "/etc/uos-docker.env has no FIRMWARE_PLATFORM"
fi

# Things that must be gone and things that must have survived.
# /usr/lib/postgresql holds the 14 we target and - when the payload ships one -
# the embedded major, of which only the client tools are left.
pg_dirs=$(ls "$(p /usr/lib/postgresql)" | sort -n | tr '\n' ' ')
pg_expected=$(printf '%s\n' "$PG_TARGET_MAJOR" $embedded_pg | sort -n | tr '\n' ' ')
[ "$pg_dirs" = "$pg_expected" ] \
    || die "unexpected PostgreSQL versions left in /usr/lib/postgresql: $pg_dirs (expected $pg_expected)"
if [ -n "$embedded_pg" ]; then
    for bin in $PG_CLIENT_BINS; do
        need_file "/usr/lib/postgresql/${embedded_pg}/bin/$bin"
    done
    for bin in $PG_SERVER_BINS; do
        need_gone "/usr/lib/postgresql/${embedded_pg}/bin/$bin"
    done
    need_gone "/usr/lib/postgresql/${embedded_pg}/lib"
    need_gone "/usr/share/postgresql/${embedded_pg}"
    # Nothing but the client programs may be left in that tree's bin/.
    pg_left=$(ls "$(p "/usr/lib/postgresql/${embedded_pg}/bin")" | sort | tr '\n' ' ')
    pg_want=$(printf '%s\n' $PG_CLIENT_BINS | sort | tr '\n' ' ')
    [ "$pg_left" = "$pg_want" ] \
        || die "unexpected programs in /usr/lib/postgresql/${embedded_pg}/bin: $pg_left (expected $pg_want)"
fi
for dir in "$(p /usr/share/postgresql)"/*/; do
    [ -d "$dir" ] || continue
    maj=${dir%/}; maj=${maj##*/}
    case $maj in
        "$PG_TARGET_MAJOR") continue ;;
        [0-9]*) die "unexpected PostgreSQL version left in /usr/share/postgresql: $maj" ;;
        *) continue ;;   # not a version directory (uos-server-conf.d, ...)
    esac
done
for bin in $PG_SERVER_BINS; do
    need_gone "/usr/lib/postgresql/${PG_TARGET_MAJOR}/bin/$bin"
done
need_gone /usr/sbin/pg-cluster-setup
need_gone /usr/sbin/pg-cluster-upgrade
need_gone /usr/lib/erlang
need_gone /usr/lib/rabbitmq
need_gone /etc/rabbitmq
need_gone /var/lib/rabbitmq
need_gone /usr/bin/epmd
need_gone /usr/lib/systemd/system/epmd.service
need_gone /etc/systemd/system/multi-user.target.wants/epmd.service
need_file /usr/bin/mongod
# The embedded MongoDB is the default: /etc/systemd/system/unifi-mongodb.service
# is the stub our entrypoint writes only at run time, when an external MongoDB
# is configured.  It must not be part of the image - and the unit must not be
# masked either, unifi.service Requires= it and would fail to start.
need_gone /etc/systemd/system/unifi-mongodb.service
need_file /usr/lib/systemd/system/unifi-mongodb.service
for bin in $PG_CLIENT_BINS; do
    need_file "/usr/lib/postgresql/${PG_TARGET_MAJOR}/bin/$bin"
done
for bin in $PG_PRUNED_CLIENTS pg_ctlcluster pg_createcluster pg_upgradecluster; do
    need_gone "/usr/bin/$bin"
done
for bin in $PG_KEEP_CLIENTS; do
    [ -L "$(p "/usr/bin/$bin")" ] || die "/usr/bin/$bin is not a pg_wrapper symlink any more"
done
[ -e "$(p /usr/bin/psql)" ] || die "/usr/bin/psql missing"
for unit in getty@tty1.service $MASK_UNITS; do
    [ "$(readlink "$(p "/etc/systemd/system/$unit")")" = /dev/null ] \
        || die "/etc/systemd/system/$unit is not masked"
done
for link in $MASK_WANTS_LINKS; do
    need_gone "/etc/systemd/system/$link"
done
if grep -qE '^[[:space:]]*mount -t tmpfs' "$(p "$NET_HELPER")"; then
    die "$NET_HELPER still mounts a tmpfs"
fi
[ "$(readlink "$(p /usr/lib/unifi/data)")" = "/var/lib/unifi" ] \
    || die "/usr/lib/unifi/data does not point at /var/lib/unifi"

log "all patches applied and verified"
