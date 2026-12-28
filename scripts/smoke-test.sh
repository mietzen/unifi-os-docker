#!/usr/bin/env bash
#
# Smoke test for a locally built mietzen/unifi-os image.
#
# Verifies the container interface the image has to provide: the entrypoint
# chain, the baked-in firmware platform, the PostgreSQL 14 client tools, the
# stub systemd units that replace the embedded PostgreSQL/RabbitMQ servers and
# the removal of those servers. No containers besides the image under test are
# started, so it runs on every CI build without any backing services.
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

# External PostgreSQL 14: client kept, server dropped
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
  ok "PostgreSQL client is 14.x (${psql_version})"
else
  bad "unexpected PostgreSQL client (${psql_bin}): ${psql_version:-no output}"
fi
check_present 'psql wrapper installed' /usr/local/bin/psql
check_present 'sudoers drop-in installed' /etc/sudoers.d/90-uos-postgres
check_absent 'embedded PostgreSQL 16 tree removed' /usr/lib/postgresql/16
check_absent 'embedded PostgreSQL 16 share dir removed' /usr/share/postgresql/16
check_absent 'PostgreSQL 14 server binary removed' /usr/lib/postgresql/14/bin/postgres
check_absent 'PostgreSQL 14 initdb removed' /usr/lib/postgresql/14/bin/initdb
check_absent 'PostgreSQL 14 pg_ctl removed' /usr/lib/postgresql/14/bin/pg_ctl
check_tool_present 'pg_isready kept' /usr/lib/postgresql/14/bin/pg_isready /usr/bin/pg_isready
check_tool_present 'pg_dumpall kept' /usr/lib/postgresql/14/bin/pg_dumpall /usr/bin/pg_dumpall
check_present 'embedded MongoDB kept' /usr/bin/mongod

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

if [ "${failures}" -ne 0 ]; then
  echo "smoke test FAILED (${failures} check(s))" >&2
  exit 1
fi
echo "smoke test passed"
