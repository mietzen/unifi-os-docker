#!/bin/sh
#
# Applies postgres/init.sql with the UniFi OS password substituted.
#
# Runs from /docker-entrypoint-initdb.d inside the postgres container, so it only
# executes while the data directory is empty (first start).
#
# Environment:
#   UOS_DB_PASSWORD  shared password of every UniFi OS role (required)
#   UOS_INIT_SQL     path of the SQL template (default: /opt/unifi-os/init.sql)
#   POSTGRES_USER    superuser used for the init connection (default: postgres)

set -eu

template="${UOS_INIT_SQL:-/opt/unifi-os/init.sql}"
password="${UOS_DB_PASSWORD:-}"

if [ -z "${password}" ]; then
  echo "init.sh: UOS_DB_PASSWORD is empty, refusing to create the UniFi OS roles" >&2
  exit 1
fi

# The template is rendered line by line with sed, a password spanning several
# lines cannot be represented there.
if [ "$(printf '%s' "${password}" | wc -l)" -ne 0 ]; then
  echo "init.sh: UOS_DB_PASSWORD contains a newline, which is not supported" >&2
  exit 1
fi

if [ ! -f "${template}" ]; then
  echo "init.sh: SQL template not found: ${template}" >&2
  exit 1
fi

# Quote for a SQL string literal first, then escape the characters that are
# special in a sed replacement.
escaped="$(printf '%s' "${password}" | sed -e "s/'/''/g" -e 's/[\\&|]/\\&/g')"

# PGHOST/PGPASSWORD must not leak in here, the superuser connects over the socket.
unset PGHOST PGPASSWORD || true

# Render to a private file first: psql reads the whole script from -f, and the
# rendered file carries the password.
rendered="$(mktemp "${TMPDIR:-/tmp}/uos-init.XXXXXX")"
trap 'rm -f -- "${rendered}"' EXIT INT TERM

sed -e "s|\$PGPASSWORD|${escaped}|g" "${template}" > "${rendered}"

psql -v ON_ERROR_STOP=1 --username "${POSTGRES_USER:-postgres}" --dbname postgres \
  -f "${rendered}"

echo "init.sh: UniFi OS roles and databases are ready"
