#!/usr/bin/env bash
#
# Smoke test for a locally built mietzen/unifi-os image.
#
# Verifies the container interface the image has to provide: the entrypoint
# chain, the baked-in firmware platform, the PostgreSQL client tools (14 and the
# newer major the payload embeds, server binaries removed), the schema grant in
# the goapp start-up scripts, the
# stub systemd units that replace the embedded PostgreSQL/RabbitMQ servers, the
# removal of those servers, the disabled tmpfs mount in the Network helper (that
# is what lets the image run without privileged or any capability) and the
# masking of the units a container cannot use. No containers besides the image
# under test are started, so it runs on every CI build without any backing
# services.
#
# Usage: scripts/smoke-test.sh <image> <uos-platform> <uos-version>
#   e.g. scripts/smoke-test.sh mietzen/unifi-os:6.0.24-amd64-1 linux-x64 6.0.24

set -euo pipefail

if [ $# -ne 3 ]; then
  echo "usage: $(basename -- "$0") <image> <uos-platform> <uos-version>" >&2
  exit 2
fi

if ! command -v docker >/dev/null 2>&1; then
  echo "$(basename -- "$0"): the docker CLI is required to run the smoke test" >&2
  exit 2
fi

IMAGE="$1"
UOS_PLATFORM="$2"
UOS_VERSION="$3"

failures=0
ok() { printf '  ok    %s\n' "$1"; }
bad() {
  printf '  FAIL  %s\n' "$1"
  failures=$((failures + 1))
}
warn() { printf '  warn  %s\n' "$1"; }

case "${UOS_PLATFORM}" in
linux-x64) expected_arch='amd64' ;;
linux-arm64) expected_arch='arm64' ;;
*)
  echo "unknown uos-platform: ${UOS_PLATFORM}" >&2
  exit 2
  ;;
esac

echo "== image config (${IMAGE})"
arch="$(docker image inspect --format '{{ .Architecture }}' "${IMAGE}")"
if [ "${arch}" = "${expected_arch}" ]; then
  ok "architecture is ${arch}"
else
  bad "architecture is ${arch}, expected ${expected_arch}"
fi

entrypoint="$(docker image inspect --format '{{ json .Config.Entrypoint }}' "${IMAGE}")"
case "${entrypoint}" in
*"/usr/local/bin/uos-entrypoint"*) ok 'entrypoint is /usr/local/bin/uos-entrypoint' ;;
*) bad "unexpected entrypoint: ${entrypoint}" ;;
esac

stopsignal="$(docker image inspect --format '{{ .Config.StopSignal }}' "${IMAGE}")"
if [ "${stopsignal}" = "SIGRTMIN+3" ]; then
  ok 'STOPSIGNAL is SIGRTMIN+3'
else
  bad "STOPSIGNAL is '${stopsignal}', expected SIGRTMIN+3"
fi

if docker image inspect --format '{{ range .Config.Env }}{{ println . }}{{ end }}' "${IMAGE}" | grep -qx 'container=docker'; then
  ok 'ENV container=docker is set'
else
  bad 'ENV container=docker is missing'
fi

echo "== image contents (${UOS_PLATFORM}, UOS ${UOS_VERSION})"
set +e
docker run --rm -i \
  --entrypoint /bin/sh \
  -e "EXPECT_PLATFORM=${UOS_PLATFORM}" \
  -e "EXPECT_VERSION=${UOS_VERSION}" \
  "${IMAGE}" -s <<'INNER'
set -u
rc=0
ok() { printf '  ok    %s\n' "$1"; }
bad() { printf '  FAIL  %s\n' "$1"; rc=1; }
warn() { printf '  warn  %s\n' "$1"; }

check_present() { if [ -e "$2" ]; then ok "$1"; else bad "$1: $2 is missing"; fi; }
check_absent() { if [ -e "$2" ]; then bad "$1: $2 is still present"; else ok "$1"; fi; }
# The client tools live either in /usr/lib/postgresql/14/bin or in /usr/bin.
check_tool_present() {
  label="$1"
  shift
  for candidate in "$@"; do
    if [ -x "${candidate}" ]; then
      ok "${label} (${candidate})"
      return 0
    fi
  done
  bad "${label}: none of $* exists"
}

# Entrypoint chain: ours -> upstream -> systemd
check_present 'our entrypoint exists' /usr/local/bin/uos-entrypoint
[ -x /usr/local/bin/uos-entrypoint ] || bad '/usr/local/bin/uos-entrypoint is not executable'
check_present 'upstream entrypoint exists' /root/uos-entrypoint.sh
check_present 'systemd is PID 1 candidate' /sbin/init

# Baked environment
check_present 'baked env file exists' /etc/uos-docker.env
if grep -Eq "^FIRMWARE_PLATFORM=\"?${EXPECT_PLATFORM}\"?$" /etc/uos-docker.env 2>/dev/null; then
  ok "FIRMWARE_PLATFORM=${EXPECT_PLATFORM}"
else
  bad "FIRMWARE_PLATFORM is not ${EXPECT_PLATFORM} in /etc/uos-docker.env"
fi
if grep -Eq "^APP_VERSION=\"?${EXPECT_VERSION}\"?$" /etc/uos-docker.env 2>/dev/null; then
  ok "APP_VERSION=${EXPECT_VERSION}"
else
  bad "APP_VERSION is not ${EXPECT_VERSION} in /etc/uos-docker.env"
fi

# External PostgreSQL 14: the 14 client tools stay as the fallback and the 14
# server binaries are gone.  The client tools of the major the payload embeds
# (16 in UOS 6.0.24) stay as well - the wrapper prefers them, because a newer
# pg_dump/pg_restore talks to an older server and not the other way round - but
# its server binaries, loadable modules and share tree go.
psql_bin=''
for candidate in /usr/lib/postgresql/14/bin/psql /usr/bin/psql; do
  if [ -x "${candidate}" ]; then
    psql_bin="${candidate}"
    break
  fi
done
if [ -z "${psql_bin}" ]; then
  bad 'no PostgreSQL client binary found'
elif psql_version="$("${psql_bin}" --version 2>&1)" && printf '%s' "${psql_version}" | grep -Eq ' 14\.'; then
  ok "PostgreSQL 14 client is 14.x (${psql_version})"
else
  bad "unexpected PostgreSQL client (${psql_bin}): ${psql_version:-no output}"
fi
check_present 'psql wrapper installed' /usr/local/bin/psql
check_present 'sudoers drop-in installed' /etc/sudoers.d/90-uos-postgres
check_absent 'PostgreSQL 14 server binary removed' /usr/lib/postgresql/14/bin/postgres
check_absent 'PostgreSQL 14 initdb removed' /usr/lib/postgresql/14/bin/initdb
check_absent 'PostgreSQL 14 pg_ctl removed' /usr/lib/postgresql/14/bin/pg_ctl
check_tool_present 'pg_isready kept' /usr/lib/postgresql/14/bin/pg_isready /usr/bin/pg_isready
check_tool_present 'pg_dumpall kept' /usr/lib/postgresql/14/bin/pg_dumpall /usr/bin/pg_dumpall
for tool in psql createdb createuser dropdb dropuser pg_dump pg_restore pg_isready pg_dumpall pg_config; do
  check_present "PostgreSQL 16 client ${tool} kept" "/usr/lib/postgresql/16/bin/${tool}"
done
for tool in postgres initdb pg_ctl pg_upgrade; do
  check_absent "PostgreSQL 16 server binary ${tool} removed" "/usr/lib/postgresql/16/bin/${tool}"
done
check_absent 'PostgreSQL 16 loadable modules removed' /usr/lib/postgresql/16/lib
check_absent 'PostgreSQL 16 share dir removed' /usr/share/postgresql/16
# The wrapper picks the highest major explicitly (no Debian pg_wrapper), which
# is what makes the 14 fallback work.
for tool in psql pg_dump pg_restore; do
  wrapper_out="$(/usr/local/bin/${tool} --version 2>&1 || true)"
  if printf '%s' "${wrapper_out}" | grep -Eq ' 16\.'; then
    ok "wrapper prefers PostgreSQL 16 for ${tool} (${wrapper_out})"
  else
    bad "/usr/local/bin/${tool} does not use PostgreSQL 16: ${wrapper_out:-no output}"
  fi
done
# The goapp services create their own databases and only granted database-level
# privileges - the schema grant is what keeps them working on PostgreSQL 15+.
goapp_schema_grant=''
for ext in /usr/lib/*/scripts/unifi-goapp-mgnt-extension.sh; do
  if grep -qF 'grant all privileges on schema public to "${user}";' "${ext}" 2>/dev/null \
     && grep -qF 'sudo -u postgres "psql" -d "${db}" <<EOF' "${ext}" 2>/dev/null; then
    goapp_schema_grant="${goapp_schema_grant}${ext} "
  fi
done
if [ -n "${goapp_schema_grant}" ]; then
  ok "goapp psql_grant grants schema public (${goapp_schema_grant})"
else
  bad 'no goapp start-up script grants schema public any more'
fi
check_present 'embedded MongoDB kept' /usr/bin/mongod

# The embedded MongoDB is the default. Its unit may not be masked (unifi.service
# Requires= it) and the stub our entrypoint writes for an external MongoDB is a
# template, not part of the image.
mongo_stub_template=/usr/local/share/uos-docker/unifi-mongodb.service
check_present 'external MongoDB stub template shipped' "${mongo_stub_template}"
if grep -q 'Type=oneshot' "${mongo_stub_template}" 2>/dev/null \
   && grep -q 'ExecStart=/bin/true' "${mongo_stub_template}" 2>/dev/null \
   && grep -q 'RemainAfterExit=yes' "${mongo_stub_template}" 2>/dev/null; then
  ok 'stub template is a one-shot /bin/true unit'
else
  bad "${mongo_stub_template} is not a one-shot /bin/true unit"
fi
if grep -q 'UOS_DOCKER_UNIFI_MONGODB_STUB' "${mongo_stub_template}" 2>/dev/null; then
  ok 'stub template carries the entrypoint marker'
else
  bad "${mongo_stub_template} has no UOS_DOCKER_UNIFI_MONGODB_STUB marker"
fi
check_present 'upstream unifi-mongodb.service kept' /usr/lib/systemd/system/unifi-mongodb.service
check_absent 'no unifi-mongodb stub installed in the image' /etc/systemd/system/unifi-mongodb.service
if [ "$(readlink /etc/systemd/system/unifi-mongodb.service 2>/dev/null || :)" = /dev/null ]; then
  bad 'unifi-mongodb.service is masked, unifi.service Requires= it'
else
  ok 'unifi-mongodb.service is not masked'
fi
if grep -q 'Requires=unifi-mongodb.service' /usr/lib/systemd/system/unifi.service.d/unifi-mongodb.conf 2>/dev/null; then
  ok 'unifi.service still Requires= unifi-mongodb.service'
else
  warn 'no Requires=unifi-mongodb.service drop-in any more - the stub may be unnecessary'
fi

# External RabbitMQ: server, Erlang and configuration dropped
check_absent 'embedded RabbitMQ removed' /usr/lib/rabbitmq
check_absent 'embedded Erlang removed' /usr/lib/erlang
check_absent 'embedded RabbitMQ config removed' /etc/rabbitmq
check_absent 'embedded RabbitMQ data dir removed' /var/lib/rabbitmq

# Stub units that satisfy the upstream Wants= links
for unit in postgresql.service postgresql@14-main.service postgresql@14-apps.service \
  postgresql-cluster@14-main.service postgresql-cluster@14-apps.service \
  postgresql-cluster-14-main-upgrade.service rabbitmq-server.service; do
  if [ -f "/etc/systemd/system/${unit}" ]; then
    ok "stub unit ${unit}"
  else
    bad "stub unit /etc/systemd/system/${unit} is missing"
  fi
done

# timedatectl wrapper (unifi-core refuses logins while NTPSynchronized reports no)
if [ -x /usr/bin/timedatectl.real ] && [ -x /usr/bin/timedatectl ]; then
  ok 'timedatectl wrapper installed'
else
  bad 'timedatectl wrapper or /usr/bin/timedatectl.real is missing'
fi

# Units a container cannot use are masked exactly like getty@tty1: an
# /etc/systemd/system/<unit> symlink to /dev/null.
for unit in snmpd.service networkd-dispatcher.service smartmontools.service \
  apt-daily.timer apt-daily.service apt-daily-upgrade.timer apt-daily-upgrade.service \
  dpkg-db-backup.timer dpkg-db-backup.service fstrim.timer fstrim.service; do
  if [ "$(readlink "/etc/systemd/system/${unit}" 2>/dev/null || :)" = /dev/null ]; then
    ok "masked unit ${unit}"
  else
    bad "masked unit /etc/systemd/system/${unit} is not a symlink to /dev/null"
  fi
done
check_absent 'smartd.service alias removed' /etc/systemd/system/smartd.service

# The *.wants links that used to pull the masked units in are gone.
for link in multi-user.target.wants/snmpd.service \
  multi-user.target.wants/networkd-dispatcher.service \
  multi-user.target.wants/smartmontools.service \
  timers.target.wants/apt-daily.timer \
  timers.target.wants/apt-daily-upgrade.timer \
  timers.target.wants/dpkg-db-backup.timer \
  timers.target.wants/fstrim.timer; do
  if [ -e "/etc/systemd/system/${link}" ] || [ -L "/etc/systemd/system/${link}" ]; then
    bad "wants link /etc/systemd/system/${link} is still present"
  else
    ok "wants link removed: ${link}"
  fi
done

# The Network helper no longer mounts a tmpfs on /var/opt/unifi/tmp (that mount
# needed CAP_SYS_ADMIN), but it still creates the directory it mounts over.
net_helper=/usr/sbin/unifi-network-service-helper
check_present 'Network service helper present' "${net_helper}"
if grep -qE '^[[:space:]]*mount -t tmpfs' "${net_helper}" 2>/dev/null; then
  bad "${net_helper} still mounts a tmpfs"
else
  ok "${net_helper} mounts no tmpfs"
fi
if grep -q 'mkdir -p "$TMPFS_DIR"' "${net_helper}" 2>/dev/null; then
  ok "${net_helper} still creates \$TMPFS_DIR"
else
  bad "${net_helper} no longer creates \$TMPFS_DIR"
fi

# Softer interface details, reported but not fatal
if [ -L /etc/systemd/system/getty@tty1.service ] || [ -e /etc/systemd/system/getty@tty1.service ]; then
  ok 'getty@tty1.service is masked'
else
  warn 'getty@tty1.service is not masked in /etc/systemd/system'
fi

exit "${rc}"
INNER
inner_rc=$?
set -e

if [ "${inner_rc}" -ne 0 ]; then
  bad "in-container checks failed (exit ${inner_rc})"
fi

echo "== entrypoint environment contract (${IMAGE})"
# Our entrypoint validates its environment before it talks to any backing
# service, so a bad EXTERNAL_MONGODB_URL fails the start-up without a database
# around - the one part of the external-MongoDB code path that is testable from
# the image alone.
entrypoint_rejects() { # <label> <value> <expected message substring>
  local label="$1" value="$2" expect="$3" out rc
  set +e
  out="$(docker run --rm \
    -e PGPASSWORD=smoke -e RABBITMQ_PASSWORD=smoke \
    -e "EXTERNAL_MONGODB_URL=${value}" \
    "${IMAGE}" 2>&1)"
  rc=$?
  set -e
  if [ "${rc}" -eq 0 ]; then
    bad "${label}: the entrypoint accepted it"
  elif ! printf '%s' "${out}" | grep -qF "${expect}"; then
    bad "${label}: unexpected output: $(printf '%s' "${out}" | tail -n 1)"
  else
    ok "${label}"
  fi
}
entrypoint_rejects 'EXTERNAL_MONGODB_URL with a foreign scheme is rejected' \
  'mysql://mongo:3306/unifi' \
  'EXTERNAL_MONGODB_URL must be a mongodb:// or mongodb+srv:// URI'
entrypoint_rejects 'EXTERNAL_MONGODB_URL with a line break is rejected' \
  "$(printf 'mongodb://mongo:27017/unifi\nsecond')" \
  'EXTERNAL_MONGODB_URL must not contain whitespace, line breaks, quotes or backslashes'

if [ "${failures}" -ne 0 ]; then
  echo "smoke test FAILED (${failures} check(s))" >&2
  exit 1
fi
echo "smoke test passed"
