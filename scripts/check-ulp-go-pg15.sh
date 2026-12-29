#!/usr/bin/env bash
#
# Is the "$1AND" template still in this ulp-go-app?
#
# The PostgreSQL 15 ceiling has one hard cause: ulp-go's SQL layer (xorm) builds
# its column lookup from a template whose "%s" is the keyword AND, glued onto the
# query parameter - PostgreSQL 15 and newer reject "$1AND" with "trailing junk
# after parameter".  Only upstream can change that, so this script answers one
# question for a new UOS release: does the binary still carry that template?
#
# What it checks: the Go binary is grepped (as text, -a) for the xorm column
# template
#
#     c.relname = $1%s AND f.attnum > 0 ORDER BY f.attnum;
#
# and, as a fallback, for the shorter "c.relname = $1%s" in case the rest of the
# query is reworded but the glued placeholder stays.
#
# What it does NOT check: whether PostgreSQL 15+ actually works.  A fixed
# ulp-go may build its SQL differently, and the public-schema grant (the other
# blocker, fixed on our side in the image) and every other statement are not
# visible here.  After this script says the template is gone, run the stack
# against the server version - see docs/adr/0003-postgresql-versions.md.
#
# Exit codes: 0 no template found (worth testing 15+), 10 template still there
# (the ceiling is unchanged), 2 usage error, 3 not a readable file.
#
# Usage: scripts/check-ulp-go-pg15.sh <path-to-ulp-go-app>
#   e.g. scripts/check-ulp-go-pg15.sh /usr/sbin/ulp-go-app

set -eu

usage() {
  echo "usage: $(basename -- "$0") <path-to-ulp-go-app>"
}

if [ "${1:-}" = "-h" ] || [ "${1:-}" = "--help" ]; then
  usage
  echo
  echo "Checks whether the xorm column template that emits \$1AND is still in the ulp-go binary."
  echo "Exit 0: not found (test PostgreSQL 15+). Exit 10: still present (ceiling unchanged)."
  exit 0
fi

if [ $# -ne 1 ]; then
  usage >&2
  exit 2
fi

binary="$1"
if [ ! -f "${binary}" ] || [ ! -r "${binary}" ]; then
  echo "not a readable file: ${binary}" >&2
  exit 3
fi

template='c.relname = $1%s AND f.attnum > 0 ORDER BY f.attnum;'

if grep -a -q -F "${template}" "${binary}"; then
  echo "still present: ${template}"
  echo "ulp-go still emits \$1AND, PostgreSQL 15+ remains unsupported."
  exit 10
fi

if grep -a -q -F 'c.relname = $1%s' "${binary}"; then
  echo "the exact template is gone, but 'c.relname = \$1%s' is still in the binary - inspect it by hand."
  exit 10
fi

echo "not found: the xorm \$1AND column template is gone from ${binary}"
echo "That is a hint, not a proof - run PostgreSQL 15+ and check that ulp-go stays active"
echo "(docs/adr/0003-postgresql-versions.md)."
exit 0
