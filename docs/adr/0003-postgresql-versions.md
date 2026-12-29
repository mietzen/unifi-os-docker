# 0003 — PostgreSQL Server Versions: 14 Is the Ceiling, and What Would Lift It

- **Status:** accepted
- **Date:** 2026-12-29

## Context

ADR 0001 put every UniFi OS service on an external `postgres:14` and said that UniFi
Network's SQL is not compatible with PostgreSQL 15 or newer. That claim came from reading
other projects' notes, not from our own test, and it named the wrong component. So it was
tested against real servers: one throwaway stack per server major, each with
`postgres/init.sql`, the built image, distinct throwaway passwords, the console setup API
(`POST /api/setup`) and the Network application, on UOS 6.0.24 / `linux-x64`.

## What was tested, and what happens on 15+

| PostgreSQL | Result |
| --- | --- |
| 14.25 | works: 9 app units active, `NRestarts=0`, console HTTPS 200, `/api/setup` succeeds |
| 15.20 | `ulp-go.service` fails (starts, panics, hits `StartLimitBurst=10`), `/api/setup` → `500 {"errors":["Console in error state already, need to reset state first"]}` |
| 16.16 | same |
| 17 | same |
| 18 | same; the `postgres:18` **image** also refuses a `/var/lib/postgresql/data` mount and wants `/var/lib/postgresql` |
| 19.0 | same |

Those results are from before the preparation described below. With it the picture changes:
a fresh PostgreSQL 15.20 / 16.16 stack boots with all nine units active (`NRestarts=0`),
`POST /api/setup` answers 200 and the console is configured, and the PostgreSQL log no longer
shows `permission denied for schema public`. The `$1AND` panic then appears on the next
`ulp-go` restart, when xorm looks up the columns of the tables that now exist: `ulp-go`
crash-loops towards its 10-restart limit and the console fails again. So the preparation
removes everything that was ours — the remaining blocker is one restart away, not gone.

The failure is one component, `ulp-go`, with two independent causes:

- **`$1AND` (the hard one).** `ulp-go-app` (Go, xorm) renders
  `… WHERE n.nspname= s.table_schema AND c.relkind = 'r'::char AND c.relname = $1AND s.table_schema = $2 AND f.attnum > 0 ORDER BY f.attnum;`
  — the `%s` of its template is the keyword `AND`, glued onto the parameter. PostgreSQL 15
  rejects that: `ERROR: trailing junk after parameter at or near "$1AND"`, and ulp-go exits
  with `panic: prepare db mgr failed pq: trailing junk after parameter at or near "$1AND" at
  position 11:75 (42601)`. Fixing it needs a new `ulp-go` build; there is nothing in the
  payload or in this image that can be tuned for it.
- **`public` schema privileges.** `ulp-go`'s start-up script creates `ulp-go-syslog` with
  `sudo -u postgres createdb` (so the database belongs to `postgres`) and only grants
  `GRANT ALL PRIVILEGES ON DATABASE`. PostgreSQL 15 stopped giving `PUBLIC` `CREATE` on
  schema `public`, so the service then gets `ERROR: permission denied for schema public`
  while creating its `systemlog` table. **This one is ours to fix, and is fixed** (below).

Everything else keeps working on 15–19: `unifi-core` (migrations and its 25 tables),
`ucs-agent`, `unifi-directory`, `unifi-identity-update`, the console's HTTPS API and
`nginx`/`unifi-mongodb`. The console fails only because `ulp-go` is down (its `errors.log`
says `[ulp] ULP does not appear to be running … ECONNREFUSED`). There are no version
assertions in the payload: `unifi-core` never asks for `server_version`, and the only
`SHOW server_version_num` in the tree is the `lib/pq` probe inside `ulp-go-app`.

Side findings:

- **UniFi Network 10.6.109 does not use PostgreSQL.** Its `ace.jar` carries
  `UNIFI_POSTGRESQL_HOST/PORT/DB_NAME/ADMIN_USER/ADMIN_PASSWORD` and a `unifi_network_admin`
  name (a later feature), but nothing sets those variables for it in this stack and its
  data is in MongoDB. `unifi-network` is one of the nine databases `init.sql` creates and
  stays empty.
- **The payload ships both majors**: `postgresql-14` and `postgresql-16` (plus their client
  packages). Nothing `Depends:` on 16, all five UOS services `Depends: postgresql-14 (>=
  14.19)`, and `/usr/sbin/pg-cluster-setup` / `pg-cluster-upgrade` hardcode
  `PG_VERSION=14`. The 16 tree in 6.0.24 is a preparation, not a supported target.
- **The client tools matter too.** `pg_dump`/`pg_dumpall` 14 refuse a newer server
  (`pg_dump: error: server version: 15.20 …; pg_dump version: 14.25 …` / `aborting because
  of server version mismatch`) and `pg_restore` 14 cannot read a `pg_dump` 17 archive
  (`unsupported version (1.16) in file header`). The console's own backup/restore path uses
  those binaries, so it would break on a newer server even with a fixed `ulp-go`.

## Decision

1. **Stay on PostgreSQL 14** — the matrix above is the evidence, and the docs now say
   *which* component is the ceiling instead of "UniFi Network's SQL".
2. **Do the preparation that does not depend on upstream**, so that a UOS release with a
   fixed `ulp-go` needs no further image work:
   - `patch.sh` keeps the **client tools of the embedded major** (`psql`, `createdb`,
     `createuser`, `dropdb`, `dropuser`, `pg_dump`, `pg_restore`, `pg_isready`, `pg_dumpall`,
     `pg_config`) and deletes its server binaries, loadable modules and share tree — same
     treatment as 14, so the image carries a 16 client that can talk to a 14 server.
     `pg-wrapper` runs the newest `/usr/lib/postgresql/*/bin/<tool>` it finds, explicitly by
     path (16 today, 14 as the fallback) instead of through Debian's `pg_wrapper`.
   - `psql_grant()` in the four go-app start-up scripts gets `GRANT ALL PRIVILEGES ON SCHEMA
     public TO <user>` (run in the database it grants on), which removes the second failure
     above for every database those scripts create themselves — including the ones they
     recreate after a console restore (they `dropdb` and `createdb` again).
   - `postgres/init.sql` creates **`ulp-go-syslog` owned by `ulp-go`**. `ulp-go`'s start-up
     script checks whether its databases exist and skips `createdb` when they do, so the
     service owns the database and therefore has `CREATE` on its `public` schema on 15+.
   - All three are no-ops on PostgreSQL 14.
3. **Route 1 (what is still missing) is upstream**: `ulp-go` has to stop emitting `$1AND`.
   Nothing in the image can fix that, and `postgres:14` stays the pinned server.

## Re-testing after a UOS release (route 1 checklist)

When `uos-update.yml` bumps the pin, check whether upstream has lifted the ceiling:

1. Is the `$1AND` construct still in `ulp-go-app`?
   `scripts/check-ulp-go-pg15.sh <rootfs>/usr/sbin/ulp-go-app` greps the binary for the xorm
   template and reports whether the `%s` placeholder is still there (its header says exactly
   what it checks and what it cannot prove).
2. If it is gone: run the same matrix as above with `postgres:15` (and 16, 17) in a
   throwaway stack — `init.sql`, the image, `POST /api/setup`, Network up — and check that
   `ulp-go` stays active and the console setup completes. Check the console's
   backup/restore round trip too, because that is what `pg_dump`/`pg_restore` feed.
3. Only then bump `postgres:14` in `docker-compose.yml`, README and this ADR, and re-word
   the "why PostgreSQL 14" sections. For 18+ remember the image's mount point moved
   (`/var/lib/postgresql`).
4. Keep `patch.sh`'s assertions in mind: with a different embedded major the client-tool
   tree of that major is kept automatically, but the version lists in
   `scripts/smoke-test.sh` name 16.

## Consequences

- The docs no longer blame UniFi Network's SQL, and they name the actual test results.
- Two of the three blockers for PostgreSQL 15+ are gone from our side; the third is an
  upstream bug in `ulp-go`.
- The image keeps both client sets: a 16 client against the 14 server works, and against a
  16 server the 16 client works. PostgreSQL 17+ servers would still need client binaries of
  that major — the wrapper would pick them up if a payload shipped them.
- One more patch on upstream text (`psql_grant()`), asserted by `patch.sh` and by
  `scripts/smoke-test.sh`, so a re-worded upstream script fails the build instead of
  silently reintroducing the problem.
