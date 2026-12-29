# 0001 — External PostgreSQL and RabbitMQ, Embedded MongoDB Stays

- **Status:** accepted
- **Date:** 2026-12-28

## Context

Ubiquiti's UniFi OS Server ships as a self-contained, systemd-based OS image that expects
to own the host: it starts its own PostgreSQL server, its own RabbitMQ (plus Erlang) and,
for UniFi Network, an embedded MongoDB — all inside the image's rootfs.

Inside a container that model fails in three ways: the databases are unreachable from
outside the container (no sane backup path), they are replaced wholesale with every UOS
release (no independent upgrades), and the image grows by a database server that the user
usually already operates.

## Decision

Run UOS as a normal container and move the stateful backing services out of it:

- **PostgreSQL 14 becomes an external container** (`postgres:14`). The server binaries of
  both majors — the embedded PostgreSQL 16 tree (server, `initdb`, `pg_ctl`, `pg_upgrade`,
  `pgbench`, ...) with its loadable modules and share tree, and the PostgreSQL 14 server
  binaries — are deleted from the rootfs; the client tools of both majors (`psql`,
  `createdb`, `createuser`, `dropdb`, `dropuser`, `pg_dump`, `pg_restore`, `pg_isready`,
  `pg_dumpall`, `pg_config`) stay and the command tools are wrapped so that UniFi OS's
  `psql`/`createdb`/`createuser`/`pg_dump`/`pg_restore` calls are transparently redirected to
  `PGHOST`/`PGPORT` with the role password injected. The wrapper prefers the newer client
  major (16), which can talk to a 14 server while a 14 client refuses a newer one — see
  [0003](0003-postgresql-versions.md). The systemd units that started the embedded server
  become no-op stubs so upstream's `Wants=` links still resolve.
- **RabbitMQ becomes an external container** (`rabbitmq:3.13`). RabbitMQ, Erlang, `epmd`
  and their configuration are removed from the rootfs, `rabbitmq-server.service` is
  stubbed. UniFi Network is pointed at it through `UNIFI_MQ_ENABLED` and the
  `SPRING_RABBITMQ_*` variables.
- **The embedded MongoDB stays** in the image. UniFi Network 9+ is built around MongoDB
  and its data model is not portable to an external instance without upstream support;
  its data directory is moved onto a volume (`/var/lib/unifi/db`), which gives the same
  backup story for the file-level data. (An *opt-in* external MongoDB was added later —
  see [0002](0002-optional-external-mongodb.md). The default did not change.)
- **The container interface is environment variables plus volumes**, documented in the
  README and implemented by our entrypoint, which renders the per-service configuration on
  every boot.

PostgreSQL is pinned to 14: `ulp-go` breaks on 15+ — tested against 15, 16, 17, 18 and 19,
see [0003](0003-postgresql-versions.md).

## Considered Options

- **Keep everything embedded, only add volumes** — rejected: retains the database servers
  inside the image, so they still cannot be upgraded or monitored independently, and
  backups would be cold copies of a live PostgreSQL data directory.
- **Externalise MongoDB too** — rejected: no upstream-supported way to point UniFi
  Network at a remote MongoDB; it would also survive no UOS upgrade better than the
  volume-backed embedded one.
- **Rewrite the rootfs from a plain base image and install UOS by hand** — rejected: the
  result would drift from Ubiquiti's payload and break on every release.
- **Patch the unit files away entirely instead of stubbing them** — rejected: upstream
  `Wants=`/`After=` links change between releases; stubs keep the boot graph intact.

## Consequences

- Backups are `pg_dumpall` + a tar of the volumes, and PostgreSQL/RabbitMQ can be upgraded
  or monitored with normal tooling.
- The image is coupled to UOS internals: unit names, `config.props` keys and the
  `psql` call sites are patched, so a UOS release can break the image. `scripts/smoke-test.sh`
  asserts the interface in CI to catch that early.
- Every UOS role shares one password (`PGPASSWORD`) — an external PostgreSQL created with
  different per-role passwords has to be reset to the shared one.
- UniFi Network's MongoDB stays rooted in the container, so MongoDB upgrades remain tied
  to UOS releases.
