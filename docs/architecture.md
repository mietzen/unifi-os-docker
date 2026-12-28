# Architecture

How `mietzen/unifi-os` is put together: what Ubiquiti ships, what we change, and how the
image talks to its external PostgreSQL and RabbitMQ.

## Split-container design

UniFi OS Server ships as a complete, systemd-based operating system image that expects to
own the machine it runs on — including its own PostgreSQL (a 16 server tree, plus 14 server
binaries) and its own RabbitMQ/Erlang. Both are stateful services that are painful inside a
container image: they cannot be upgraded independently of a UniFi OS Server release, their
data hides in the image's rootfs, and every UniFi OS Server release replaces them.

We therefore run three containers:

| Container | Image | Holds |
| --- | --- | --- |
| `unifi-os` | `mietzen/unifi-os` | Ubiquiti's UOS rootfs + the embedded MongoDB that UniFi Network uses |
| `postgres` | `postgres:14` | every UniFi OS database and role |
| `rabbitmq` | `rabbitmq:3.13-management` | the queues between UniFi OS services |

See [adr/0001-external-postgres-and-rabbitmq.md](adr/0001-external-postgres-and-rabbitmq.md)
for the reasoning, including why the embedded MongoDB stays.

## Boot sequence

```
docker start
  └─ /usr/local/bin/uos-entrypoint            (ours)
       ├─ wait for PostgreSQL (pg_isready) and RabbitMQ (TCP port)
       ├─ prepare /data, /srv, /persistent, /var/lib/unifi, TLS material
       ├─ render external-service configuration (see below)
       └─ exec /root/uos-entrypoint.sh        (Ubiquiti's, unmodified)
            ├─ write /usr/lib/{platform,product_name,app_model,version}
            ├─ persist UOS_UUID in /data/uos_uuid
            └─ exec /sbin/init                (systemd)
                 └─ unifi-core, ulp-go, unifi-mongodb, unifi, nginx, ...
```

`STOPSIGNAL SIGRTMIN+3` and `ENV container=docker` let systemd shut down cleanly when the
container is stopped.

## What is removed from the upstream rootfs

| Removed | Replaced by |
| --- | --- |
| PostgreSQL 16 tree (`/usr/lib/postgresql/16`, `/usr/share/postgresql/16`) | external `postgres:14` |
| PostgreSQL 14 **server** binaries (`postgres`, `postmaster`, `initdb`, `pg_ctl`, `pg_upgrade`, `pgbench`, ...) | external `postgres:14`; the PostgreSQL 14 **client** tools (`psql`, `createdb`, `createuser`, `dropdb`, `dropuser`, `pg_dump`, `pg_restore`, `pg_isready`, `pg_dumpall`, `pg_config`) stay and our wrappers point them at the external server |
| RabbitMQ + Erlang (`/usr/lib/rabbitmq`, `/usr/lib/erlang`, `/etc/rabbitmq`, `/var/lib/rabbitmq`) | external `rabbitmq:3.13` |

The embedded MongoDB that UniFi Network uses is **not** removed; its data directory is
moved onto the `/var/lib/unifi` volume.

The systemd units those servers used are kept alive as **stub units** — one-shot units
whose `ExecStart` is `/bin/true` with `RemainAfterExit=yes`:

`postgresql.service`, `postgresql@14-main.service`, `postgresql@14-apps.service`,
`postgresql-cluster@14-main.service`, `postgresql-cluster@14-apps.service`,
`postgresql-cluster-14-main-upgrade.service`, `rabbitmq-server.service`

Upstream's `Wants=` links still point at them, so the boot graph is unchanged and nothing
waits for a service that will never come up. The RabbitMQ high-tier-tuning drop-in and
`epmd` unit/socket links are dropped, and `getty@tty1.service` (upstream wants a console
getty) is masked.

## Patches applied to the image

| Patch | Why |
| --- | --- |
| `unifi-core_advanced`: `discoveryClientUrl` points at `localhost` instead of `host.docker.internal` | that hostname does not resolve inside the container |
| `/etc/default/unifi`: `UNIFI_DATA_DIR=/var/lib/unifi`, `UNIFI_MONGODB_DATA_DIR=/var/lib/unifi/db`, plus a `/usr/lib/unifi/data` symlink | puts UniFi Network's data, including the embedded MongoDB, on a volume |
| PostgreSQL and RabbitMQ removed, units stubbed (see above) | split-container design |
| `pg-wrapper` (`psql`, `createdb`, `createuser`, `dropdb`, `dropuser`, `pg_dump`, `pg_restore` symlinks) | UniFi OS calls those binaries without connection parameters; the wrapper injects `PGHOST`/`PGPORT`, resolves the password for the role the call authenticates as — `-U <role>`, otherwise the effective user, which is what `sudo -u postgres …` calls are — from `/data/postgres-roles`, and adds `--no-password` |
| `dropuser` is a no-op | the console's restore drops and recreates roles without a password, which would lock every service out of the external database |
| `timedatectl` wrapper (`/usr/bin/timedatectl.real` keeps the original) | `unifi-core` refuses console logins while `timedatectl show --property=NTPSynchronized` reports `no`, which is always the case in a container |
| `/etc/sudoers.d/90-uos-postgres` | keeps `/usr/local/bin` first in `secure_path` and passes `PGHOST`/`PGPORT`/`PGPASSWORD` through sudo |

## External service wiring

The entrypoint renders the configuration of every UOS service on each boot, so the
container is configured entirely from its environment variables.

**PostgreSQL** — `/data/postgres-roles` holds `<role> <password>` for every UniFi OS role,
plus the `postgres` superuser entry when `PGSUPERUSER_PASSWORD` is set; it is the table
`pg-wrapper` reads. UniFi OS's start-up scripts check and create their roles as `postgres`,
so without that entry — and with a `postgres` password that differs from `PGPASSWORD` —
`ulp-go.service` cannot come up, which is why `docker-compose.yml` passes the superuser
password. These values are also part of the container's systemd manager environment, which
is what makes the wrappers work through `sudo` — and means every service inside the
container can read them.
Per-service connection props (`/data/<service>/ws/config.props`, and
`/etc/ulp-go/config.props`) carry `db.host`, `db.port`, `db.name`, `db.username`,
`db.password` and `db.encrypted=false`. The services are `ulp-go`, `unifi-credential-server`,
`ucs-user-assets`, `unifi-directory`, `ucs-agent`, `unifi-identity-update` and `uid`.

**RabbitMQ** — `/var/lib/unifi/env-overrides` gets `UNIFI_MQ_ENABLED=true`,
`SPRING_RABBITMQ_{HOST,PORT,USERNAME,PASSWORD}` and the `UNIFI_POSTGRESQL_*` variables;
`/var/lib/unifi/system.properties` gets `rmq.host`, `rmq.port`, `rmq.username`,
`rmq.password` and, when set, `system_ip` from `UOS_SYSTEM_IP`. Existing keys in
`system.properties` are preserved.

**TLS** — `/data/unifi-core/config/unifi-core.{crt,key,ca.crt}` is generated as a
self-signed certificate (CN `unifi.local`, RSA 2048, 3650 days) when missing.

The full environment variable table is in the [README](../README.md#environment-variables).

## Volumes

| Path | Content | Why it matters |
| --- | --- | --- |
| `/data` | unifi-core config, certificates, `uos_uuid`, per-service `config.props` | regenerated config, persistent identity |
| `/srv` | `/srv/unifi-core` | unifi-core's working directory |
| `/persistent` | `/persistent/.config` | UOS config persistence |
| `/var/lib/unifi` | UniFi Network data, `db/` (MongoDB), `env-overrides`, `system.properties` | the data you cannot lose |
| `/var/log` | logs | optional |

## Image build pipeline

```
uos-version.env ──▶ download installer (SHA256-verified)
                     └─ binwalk -e ──▶ image.tar (OCI archive, uosserver:uosserver)
                         └─ skopeo copy + umoci unpack ──▶ rootfs (~1.9 GB, Debian 13)
                             └─ apply patches + image/rootfs files ──▶ mietzen/unifi-os
```

Nothing is rebuilt from source: the rootfs is Ubiquiti's own, extracted bit for bit and
then modified. Only the identity of that release is baked into `/etc/uos-docker.env` —
`APP_VERSION` from `UOS_VERSION`, `FIRMWARE_PLATFORM` from the build's `TARGETARCH`, plus
the static `APP_MODEL` and `PRODUCT_NAME`. The installer URLs and checksums stay in the
build, they never reach the image.

## Ports and networking

The container joins the compose network like any other container; UniFi devices talk to
the published host ports:

| Port | Protocol | Purpose |
| --- | --- | --- |
| 443 | TCP | console UI/API (nginx) |
| 8080 | TCP | device inform |
| 3478 | UDP | STUN |
| 10001 | UDP | device discovery |
| 5514 | UDP | syslog |

`UOS_SYSTEM_IP` is the address UniFi Network hands to devices, so it has to be the one
they can reach — not the container IP.

## Why PostgreSQL 14

UniFi Network's SQL layer is not compatible with PostgreSQL 15 or newer (the `$1AND`
placeholder syntax `ulp-go` emits was removed). `postgres:14` is therefore a hard ceiling,
not a minimum, and Dependabot is configured to leave the major version alone.
