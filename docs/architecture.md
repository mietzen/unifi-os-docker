# Architecture

How `mietzen/unifi-os` is put together: what Ubiquiti ships, what we change, and how the
image talks to its external PostgreSQL, RabbitMQ and (optionally) MongoDB.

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
| `mongo` *(optional)* | `mongo:4.4` | UniFi Network's database instead of the embedded one — opt-in via `EXTERNAL_MONGODB_URL` |

See [adr/0001-external-postgres-and-rabbitmq.md](adr/0001-external-postgres-and-rabbitmq.md)
for the reasoning, including why the embedded MongoDB stays, and
[adr/0002-optional-external-mongodb.md](adr/0002-optional-external-mongodb.md) for the
opt-in external MongoDB.

## Boot sequence

```
docker start
  └─ /usr/local/bin/uos-entrypoint            (ours)
       ├─ wait for PostgreSQL (pg_isready) and RabbitMQ (TCP port)
       ├─ prepare /data, /srv, /persistent, /var/lib/unifi, TLS material
       ├─ render external-service configuration (see below)
       ├─ stub or unstub unifi-mongodb.service  (external MongoDB only)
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
| PostgreSQL **server** binaries of both majors: the embedded 16 tree's `bin/` (the 16 server, `initdb`, `pg_ctl`, `pg_upgrade`, ...) with its loadable modules (`/usr/lib/postgresql/16/lib`) and its share tree, and the PostgreSQL 14 server binaries in `/usr/lib/postgresql/14/bin` | external `postgres:14`; the **client** tools (`psql`, `createdb`, `createuser`, `dropdb`, `dropuser`, `pg_dump`, `pg_restore`, `pg_isready`, `pg_dumpall`, `pg_config`) stay in both trees and our wrappers point them at the external server — preferring the newer major, see below |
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
`epmd` unit/socket links are dropped.

`unifi-mongodb.service` follows the same pattern, but at *run* time instead of build time:
the image ships the template `/usr/local/share/uos-docker/unifi-mongodb.service` and
`uos-entrypoint` installs it as `/etc/systemd/system/unifi-mongodb.service` only when an
external MongoDB is configured, removing it again when the embedded database is the target
(see [External service wiring](#external-service-wiring)). The embedded mongod and its unit
stay untouched in the image — the unit must not be masked, `unifi.service` requires it.

## What is masked

`getty@tty1.service` (upstream wants a console getty) and every unit that either does
nothing useful in a container or would need a capability are **masked**: an
`/etc/systemd/system/<unit>` symlink to `/dev/null`, with the `*.wants` links that pulled
them in removed, plus the `deb-systemd-helper` enablement state so a package reinstall
cannot re-enable them.

| Masked | Why |
| --- | --- |
| `snmpd.service` | binds UDP 161, but the configuration file its drop-in points at is not part of the payload |
| `networkd-dispatcher.service` | waits for a `systemd-networkd` that is not active |
| `smartmontools.service` (+ the `smartd.service` alias) | is skipped on a VM — it only starts when it detects no virtual machine |
| `apt-daily.timer`, `apt-daily.service`, `apt-daily-upgrade.timer`, `apt-daily-upgrade.service`, `dpkg-db-backup.timer`, `dpkg-db-backup.service`, `fstrim.timer`, `fstrim.service` | distribution maintenance for an OS that is not updated in place inside a container |

Kept: `cron`, `dbus`, `systemd-journald`, `systemd-logind`, the audit units
(`fluent-bit-audit`, `unifi-audit-protect`, `unifi-audit-cleanup.timer`,
`audit-shipper.socket`), `logrotate.timer`, `systemd-tmpfiles-clean.timer` and every
`unifi-*` unit.

## What the container needs

The last operation in the payload that wanted `CAP_SYS_ADMIN` was a tmpfs mount in UniFi
Network's start-up helper (`/usr/sbin/unifi-network-service-helper`); with that mount
disabled the image runs **without `privileged` and without any `cap_add`**. The masked
units above are hygiene — they keep the boot quiet, they are not what removed the
capability.

| Needed | Why |
| --- | --- |
| `cgroup: host` (`--cgroupns=host`, Podman `--systemd=always`) | systemd has to own the cgroup namespace |
| `/sys/fs/cgroup:/sys/fs/cgroup:rw` bind | systemd creates its cgroup hierarchy there; without the read-write bind the container exits immediately |
| tmpfs on `/run`, `/run/lock`, `/tmp` | paths systemd and UOS expect to be writable and disposable |

With that, `systemctl is-system-running` reports `running` (not `degraded`), zero failed
units, the UniFi application units active and `https://<container>:443` answering.

Three things to know about the boundaries:

- **Do not add `cap_add: SYS_ADMIN` on its own.** Without
  `security_opt: apparmor:unconfined` systemd then fails at boot with *Failed to remount
  root directory as MS_SLAVE: Permission denied*.
- **Unit sandboxing is skipped.** `ProtectSystem`, `PrivateTmp`, `ProtectHome` and friends
  have no effect without `SYS_ADMIN`; upstream's own `fluent-bit-audit` drop-in already
  assumes that. The read-write `/sys/fs/cgroup` bind, on the other hand, does give root
  inside the container write access to the host's cgroup tree.
- **`LINUX_IMMUTABLE` is not needed either.** UniFi's audit protection wants `+a` on
  `/data/audit`, but `chattr`/`lsattr` are not part of the UOS payload, so the attribute is
  never applied — privileged or not.

## Patches applied to the image

| Patch | Why |
| --- | --- |
| `unifi-core_advanced`: `discoveryClientUrl` points at `localhost` instead of `host.docker.internal` | that hostname does not resolve inside the container |
| `/etc/default/unifi`: `UNIFI_DATA_DIR=/var/lib/unifi`, `UNIFI_MONGODB_DATA_DIR=/var/lib/unifi/db`, plus a `/usr/lib/unifi/data` symlink | puts UniFi Network's data, including the embedded MongoDB, on a volume |
| PostgreSQL and RabbitMQ removed, units stubbed (see above) | split-container design |
| Units a container cannot use masked, their `*.wants` links and `smartd.service` alias removed | no capabilities, no failed units — see [What is masked](#what-is-masked) |
| `/usr/sbin/unifi-network-service-helper`: the `mount -t tmpfs … /var/opt/unifi/tmp` line is commented out, the `mkdir`/`chown` above it stay | that mount was the last operation needing `CAP_SYS_ADMIN`; nothing depends on `/var/opt/unifi/tmp` being a tmpfs |
| `pg-wrapper` (`psql`, `createdb`, `createuser`, `dropdb`, `dropuser`, `pg_dump`, `pg_restore` symlinks) | UniFi OS calls those binaries without connection parameters; the wrapper injects `PGHOST`/`PGPORT`, resolves the password for the role the call authenticates as — `-U <role>`, otherwise the effective user, which is what `sudo -u postgres …` calls are — from `/data/postgres-roles`, and adds `--no-password`; it runs the client program of the highest PostgreSQL major in `/usr/lib/postgresql/*/bin` (16 today) with 14 as the fallback, explicitly by path instead of through Debian's `pg_wrapper` |
| `psql_grant()` in the go-app start-up scripts (`/usr/lib/{ulp-go,ucs-agent,unifi-directory,unifi-identity-update}/scripts/unifi-goapp-mgnt-extension.sh`) runs `GRANT ALL … ON SCHEMA public` too, in the database it grants on | those scripts create their databases as `sudo -u postgres createdb` and only granted database-level privileges; PostgreSQL 15 removed `CREATE` on schema `public` from `PUBLIC`, so the services could no longer create their tables |
| `dropuser` is a no-op | the console's restore drops and recreates roles without a password, which would lock every service out of the external database |
| `timedatectl` wrapper (`/usr/bin/timedatectl.real` keeps the original) | `unifi-core` refuses console logins while `timedatectl show --property=NTPSynchronized` reports `no`, which is always the case in a container |
| `/etc/sudoers.d/90-uos-postgres` | keeps `/usr/local/bin` first in `secure_path` and passes `PGHOST`/`PGPORT`/`PGPASSWORD` through sudo |
| `/usr/local/share/uos-docker/unifi-mongodb.service` | template of the stub `uos-entrypoint` installs as `/etc/systemd/system/unifi-mongodb.service` when `EXTERNAL_MONGODB_URL` (or a console-written `MONGO_CONNECTION_OVERRIDE`) points Network at an external MongoDB — the embedded mongod stays the default, so the template is not an installed unit |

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

`env-overrides` is *shared* with the console, which appends its own keys to it — the
`MONGO_CONNECTION_OVERRIDE` of the external-MongoDB toggle and the `UNIFI_JVM_OPTS` of its
Network memory limit setting. The entrypoint therefore merges instead of overwriting: it
drops only the keys it owns (`UNIFI_MQ_ENABLED`, `UNIFI_POSTGRESQL_*`, `SPRING_RABBITMQ_*`,
its own header line) and keeps every other line verbatim, in the same style as
`system.properties`. Replacing the whole file would silently throw those settings away on
every boot.

**MongoDB** (optional) — with `EXTERNAL_MONGODB_URL` set, `MONGO_CONNECTION_OVERRIDE=<uri>`
is appended to `env-overrides` (that variable is what Network reads to skip the embedded
database), and `/etc/systemd/system/unifi-mongodb.service` is replaced by the stub from
`/usr/local/share/uos-docker/unifi-mongodb.service` so the embedded mongod does not start.
`unifi.service` has a hard `Requires=/After=unifi-mongodb.service` drop-in, so the unit has
to stay startable — masking it would break Network. Without `EXTERNAL_MONGODB_URL` a
`MONGO_CONNECTION_OVERRIDE` the console wrote is honoured instead, and if there is none the
stub is removed again so the upstream unit runs the embedded mongod. The console rewrites
`127.0.0.1`/`localhost` to `host.docker.internal` when it saves; the entrypoint rewrites the
host list back to `127.0.0.1` when it writes the line. The URI is probed for up to 30 s and
a warning is logged when nothing answers — the container boots either way. The mongod
binaries stay in the image: this is a switch, not a removal.

**TLS** — `/data/unifi-core/config/unifi-core.{crt,key,ca.crt}` is generated as a
self-signed certificate (CN `unifi.local`, RSA 2048, 3650 days) when missing.

The full environment variable table is in the [README](../README.md#environment-variables).

## Volumes

| Path | Content | Why it matters |
| --- | --- | --- |
| `/data` | unifi-core config, certificates, `uos_uuid`, per-service `config.props` | regenerated config, persistent identity |
| `/srv` | `/srv/unifi-core` | unifi-core's working directory |
| `/persistent` | `/persistent/.config` | UOS config persistence |
| `/var/lib/unifi` | UniFi Network data, `db/` (MongoDB), `env-overrides`, `system.properties` | the data you cannot lose — with `EXTERNAL_MONGODB_URL` the Network data lives in the external MongoDB instead and `db/` stays unused |
| `/var/log` | logs | optional |

## Image build pipeline

```
uos-version.env ──▶ download installer (SHA256-verified; self-extracting ELF, embedded ZIP)
                     └─ unzip -p ──▶ image.tar (OCI archive, uosserver:uosserver)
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

`postgres:14` is a hard ceiling, not a minimum, and Dependabot is configured to leave the
major version alone. Tested against 15, 16, 17, 18 and 19: on every newer server the console
does not get past its setup API, because `ulp-go` panics while it prepares its database.

- Its SQL layer (xorm) renders the column lookup `… c.relname = $1AND s.table_schema = $2
  …`; PostgreSQL 15 and newer reject that with `trailing junk after parameter at or near
  "$1AND"`.
- Because `ulp-go-syslog` was created by `sudo -u postgres createdb`, the service then also
  hits `permission denied for schema public` — PostgreSQL 15 stopped granting `CREATE` on
  schema `public` to `PUBLIC`.

`unifi-core`, `ucs-agent`, `unifi-directory` and `unifi-identity-update` themselves work on
15–19, and UniFi Network 10.6.109 does not talk to PostgreSQL at all (its jar carries
`UNIFI_POSTGRESQL_*` names, nothing sets them). The client-tool side is already prepared: the
image keeps the 16 client tools and `pg-wrapper` prefers them, and the schema grant above
removes the second failure. See
[adr/0003-postgresql-versions.md](adr/0003-postgresql-versions.md) for the matrix, the exact
error messages and the checklist for re-testing a new UOS release.

## Why MongoDB 4.4

The embedded server is 3.6.23, and UniFi Network 10's feature compatibility version table
ends at 4.4 — `5.0` and `7.0` are not in it. An external MongoDB therefore has to be 3.6 to
4.4; `mongo:4.4` is the sensible target. Dumping the embedded database with the 4.4 tools
works (validated against 3.6.23), so no second tool image is needed for a migration — see
[Migrating the embedded database](../README.md#migrating-the-embedded-database).
