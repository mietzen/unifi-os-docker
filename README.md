# Disclaimer

**This project is not related to, endorsed by or developed by Ubiquiti Inc.**

**All trademarks, logos and brand names are the property of their respective owners. All company, product and service names used in this project are for identification purposes only. Use of these names, trademarks and brands does not imply endorsement.**

# UniFi OS Server in Docker

`mietzen/unifi-os` packages the **official UniFi OS Server** payload that Ubiquiti ships
with its installer as a Docker image — with the stateful backing services moved out into
their own containers:

| Container | Image | Purpose |
| --- | --- | --- |
| `unifi-os` | `mietzen/unifi-os` (this repo) | Ubiquiti's UniFi OS Server rootfs, systemd based, unmodified apart from the patches described in [docs/architecture.md](docs/architecture.md) |
| `postgres` | `postgres:14` | external PostgreSQL 14 for every UniFi OS service |
| `rabbitmq` | `rabbitmq:3.13-management` | external RabbitMQ queue broker |

Only the embedded PostgreSQL 16 tree, the PostgreSQL 14 **server** binaries and
RabbitMQ/Erlang are removed. The PostgreSQL 14 **client** tools stay — `psql`, `createdb`,
`createuser`, `dropdb`, `dropuser`, `pg_dump`, `pg_restore`, `pg_isready`, `pg_dumpall` and
`pg_config`; the wrappers in the image point them at the external server. The embedded
MongoDB that UniFi Network uses stays as well. The containers above replace what the image
drops, and can be backed up, monitored and upgraded independently of a UniFi OS Server
release.

> **Unofficial and experimental.** Ubiquiti does not support running UniFi OS Server in a
> container. A UniFi OS Server release can change its internals at any time and break
> this image.

## Requirements

- Docker with Compose v2 — the compose file uses the Docker-only `cgroup: host` key
- Podman should work with `--systemd=always` instead of `cgroup: host` and the same
  `/sys/fs/cgroup` bind, but the setup here is verified with Docker
- `linux/amd64` or `linux/arm64` host
- The container runs `systemd` as PID 1, so it needs the host cgroup namespace
  (`cgroup: host` in Compose), a read-write bind of `/sys/fs/cgroup` and tmpfs mounts on
  `/run`, `/run/lock` and `/tmp`. `privileged` and `cap_add` are **not** needed: the only
  operation in the payload that wanted `CAP_SYS_ADMIN` — a tmpfs mount in UniFi Network's
  start-up helper — is disabled in the image
- Disk: the image is several GB (Ubiquiti's installer payload), plus the data volumes
- **PostgreSQL 14 is a hard requirement.** UniFi Network's SQL is not compatible with
  PostgreSQL 15 or newer

**Note on secrets:** `PGPASSWORD`, `PGSUPERUSER_PASSWORD` and the `RABBITMQ_*` values are
exported into the container's systemd manager environment, so every service inside the
container can read them — that is also what makes `sudo -E` work in there. Keep that in
mind before you run anything untrusted inside the container.

**Note on isolation:** the read-write bind of `/sys/fs/cgroup` gives root inside the
container write access to the host's cgroup tree. systemd's unit sandboxing (`ProtectSystem`,
`PrivateTmp`, `ProtectHome`, …) is silently skipped without `SYS_ADMIN` — upstream's own
`fluent-bit-audit` drop-in already assumes that. The container itself runs without
`privileged` and without any added capability.

## Quick start

```shell
git clone https://github.com/mietzen/unifi-os-docker.git
cd unifi-os-docker

cp .env.example .env
$EDITOR .env              # set POSTGRES_PASSWORD, PGPASSWORD and RABBITMQ_PASSWORD
chmod 600 .env

docker compose up -d
docker compose logs -f unifi-os
```

The first start takes a few minutes: systemd boots, the databases and RabbitMQ are
initialised, and the console is brought up. Then open
`https://<docker-host>:11443` and create the owner account.

Anything that should reach UniFi devices has to be reachable on the host ports listed
below — `UOS_SYSTEM_IP` tells UniFi Network which address to hand out to them.

## Environment variables

| Variable | Default | Description |
| --- | --- | --- |
| `PGHOST` | `postgres` | Host of the external PostgreSQL 14 |
| `PGPORT` | `5432` | Port of the external PostgreSQL 14 |
| `PGUSER` | `unifi-core` | Database role used by the console and UniFi OS core |
| `PGPASSWORD` | *(required)* | Password shared by every UniFi OS database role |
| `PGSUPERUSER_PASSWORD` | *(required)* | Password of the `postgres` superuser, used by the wrappers for the role and bootstrap calls UniFi OS makes as `postgres`. It has to be the real superuser password of the external server; leave it unset only when that password is the same as `PGPASSWORD` |
| `RABBITMQ_URI` | *(optional)* | Full AMQP URI, e.g. `amqp://unifi:secret@rabbitmq:5672` — `amqp://` only, `amqps://` is rejected. Takes precedence over the four variables below |
| `RABBITMQ_HOST` | `rabbitmq` | RabbitMQ host (fallback when `RABBITMQ_URI` is unset) |
| `RABBITMQ_PORT` | `5672` | RabbitMQ port |
| `RABBITMQ_USERNAME` | `unifi` | RabbitMQ user |
| `RABBITMQ_PASSWORD` | *(required unless `RABBITMQ_URI` is set)* | RabbitMQ password |
| `UOS_SYSTEM_IP` | *(optional)* | IP written to `system_ip` in UniFi Network's `system.properties` (inform/STUN address) |
| `TZ` | *(optional)* | Timezone inside the container |

The external PostgreSQL and RabbitMQ connections are configured from these variables on
every boot, so changing them and restarting the container is enough.

`PGSUPERUSER_PASSWORD` is not only used for console restores: the PostgreSQL wrappers in
the image resolve the superuser password for the role and bootstrap calls UniFi OS runs as
`postgres` while it starts, which is why `docker-compose.yml` passes the
`POSTGRES_PASSWORD` of its `postgres` container in — it has to be the real superuser
password of that server. Without it the wrappers fall back to `PGPASSWORD`, which only
authenticates as `postgres` when both passwords are the same; the entrypoint logs a warning
about it, and with different passwords `ulp-go.service` will not come up.

`RABBITMQ_URI` has to be a plain `amqp://` URI (`amqps://` is rejected with an error), and
it is parsed as-is, without percent-decoding — a password containing `@`, `/` or `:`
cannot be expressed in it. Use the four `RABBITMQ_*` variables in that case; the compose
file uses them anyway.

## Volumes

| Path | Content |
| --- | --- |
| `/data` | UniFi OS persistent data (unifi-core config, ulp-go, identity, certificates) |
| `/srv` | unifi-core srv directory (`/srv/unifi-core`) |
| `/persistent` | UniFi OS config persistence (`/persistent/.config`) |
| `/var/lib/unifi` | UniFi Network data, including the embedded MongoDB in `db/` |
| `/var/log` | optional logs (commented out in the compose file) |

The shipped `docker-compose.yml` bind-mounts `/data`, `/srv`, `/persistent` and
`/var/lib/unifi` under `./data/unifi-os/`. Back that directory up together with the
PostgreSQL and RabbitMQ data to have a complete backup.

## Ports

| Port | Protocol | Purpose |
| --- | --- | --- |
| 443 | TCP | Console UI / API (the compose file publishes it on host port 11443) |
| 8080 | TCP | Device inform |
| 3478 | UDP | STUN |
| 10001 | UDP | Device discovery |
| 5514 | UDP | Syslog |

SNMP is not served — see [Limitations](#limitations).

The console serves a self-signed certificate (CN `unifi.local`) that is generated on first
start into `/data/unifi-core/config/` — `unifi-core.crt`, `unifi-core.key` and `ca.crt`.
Drop your own pair (plus a `ca.crt`) into that directory *before* the first start if you
want a trusted certificate; the image only generates them when one of the three is missing
or empty.

## PostgreSQL setup

The external PostgreSQL 14 needs these roles — all with `LOGIN`, `CREATEDB` and the same
password, which is the `PGPASSWORD` handed to the `unifi-os` container:

`unifi-core`, `ulp-go`, `uid`, `unifi-credential-server`, `unifi-directory`, `ucs-agent`,
`ucs-update`, `unifi-identity-update`, `unifi-network`

and these databases:

| Database | Owner |
| --- | --- |
| `unifi-core` | `unifi-core` |
| `ulp-go` | `ulp-go` |
| `uid` | `uid` |
| `unifi-credential-server` | `unifi-credential-server` |
| `ucs-user-assets` | `unifi-credential-server` |
| `unifi-directory` | `unifi-directory` |
| `ucs-agent` | `ucs-agent` |
| `unifi-identity-update` | `ucs-update` |
| `unifi-network` | `unifi-network` |

`postgres/init.sql` creates all of it and is idempotent. The compose file mounts
`postgres/init.sh` into `/docker-entrypoint-initdb.d`, so a fresh `postgres:14` container
creates the roles and databases on first start without any manual work.

To apply it to a PostgreSQL container that already has a data directory, run the same
script by hand — it is idempotent:

```shell
docker compose exec -T postgres sh /docker-entrypoint-initdb.d/10-unifi-os.sh
```

Or, if you run PostgreSQL outside Docker, replace every `$PGPASSWORD` occurrence in
`postgres/init.sql` with the password and run it:

```shell
psql -v ON_ERROR_STOP=1 -U postgres -d postgres -f init.sql
```

## RabbitMQ setup

The external RabbitMQ needs a user with permissions on the default vhost `/`. The
`rabbitmq:3.13-management` container creates it from `RABBITMQ_DEFAULT_USER` and
`RABBITMQ_DEFAULT_PASS` on first start, which is what `docker-compose.yml` uses.

For an existing RabbitMQ, either hand the credentials to the container via
`RABBITMQ_URI`/`RABBITMQ_*`, or create the user manually:

```shell
rabbitmqctl add_user unifi '<password>'
rabbitmqctl set_permissions -p / unifi ".*" ".*" ".*"
```

## First start

1. `docker compose up -d`
2. Wait until `docker compose ps` reports the `unifi-os` container as healthy (the
   healthcheck probes TCP 443, the first boot takes several minutes).
3. Open `https://<docker-host>:11443`, accept the self-signed certificate.
4. Create the owner account — this is the first-boot login of UniFi OS Server, the
   account lives in the external PostgreSQL afterwards.
5. Optionally set `UOS_SYSTEM_IP` and restart if devices should be informed about a
   specific address.

If a service does not come up, `docker exec unifi-os systemctl --failed` lists the units
that did not start.

## Upgrades

Every image tag carries the UniFi OS Server version. The shipped `docker-compose.yml`
pulls `mietzen/unifi-os:latest`, so upgrading is:

```shell
docker compose pull
docker compose up -d
```

To follow a specific release instead of `latest`, pin it in your compose file:

```yaml
services:
  unifi-os:
    image: mietzen/unifi-os:6.0.24
```

Then edit the tag and run `docker compose pull && docker compose up -d` to move on.

All state lives in the volumes and in the external PostgreSQL/RabbitMQ containers, so
replacing the `unifi-os` container is a normal upgrade. Read Ubiquiti's release notes
before jumping major versions.

## Backups

Back up all three pieces — the image container holds no state of its own:

```shell
# 1. UniFi OS data volumes (stop the container first for a consistent MongoDB copy)
docker compose stop unifi-os
tar czf unifi-os-data-$(date +%F).tar.gz data/unifi-os
docker compose start unifi-os

# 2. PostgreSQL 14 (roles, databases and data)
docker compose exec -T postgres pg_dumpall -U postgres > postgres-$(date +%F).sql

# 3. RabbitMQ definitions (queues are mostly transient)
docker compose exec -T rabbitmq rabbitmqctl export_definitions - > rabbitmq-definitions-$(date +%F).json
```

Restore in the opposite order: start `postgres` and `rabbitmq` first, load the SQL dump
into the postgres container, import the RabbitMQ definitions, then start `unifi-os` and
untar the data volumes back into `data/`:

```shell
docker compose up -d postgres rabbitmq
docker compose exec -T postgres psql -v ON_ERROR_STOP=1 -U postgres -d postgres \
  < postgres-<date>.sql
docker compose exec -T rabbitmq rabbitmqctl import_definitions - \
  < rabbitmq-definitions-<date>.json
tar xzf unifi-os-data-<date>.tar.gz
docker compose up -d
```

Without a backup of the PostgreSQL data the console has no accounts and UniFi Network has
no configuration — the UniFi OS Server volumes alone are not enough.

## How the image is built

The image is built from Ubiquiti's own installer, not from a rebuilt rootfs:

1. `uos-version.env` pins a UniFi OS Server release (version, installer URL and SHA256
   for `amd64` and `arm64`).
2. The build downloads that installer, verifies the SHA256, and extracts the OCI image
   archive embedded in it: the installer is a self-extracting ELF with an embedded ZIP,
   so `unzip -p <installer> image.tar` pulls out `image.tar` directly (binwalk is not
   needed).
3. `skopeo` + `umoci` unpack the OCI image into a rootfs, which becomes the container
   filesystem of `mietzen/unifi-os`.
4. The patches described in [docs/architecture.md](docs/architecture.md) are applied: the
   embedded PostgreSQL 16 tree and the PostgreSQL 14 server binaries are removed (the
   PostgreSQL 14 client tools stay, the systemd units become no-op stubs), RabbitMQ/Erlang
   is removed, the units a container cannot use are masked (see
   [Limitations](#limitations)), database calls are pointed at the external services, and
   our entrypoint renders the configuration for them on boot.

Both architectures come out of the same Dockerfile and the same patch set; only the
installer — and with it `FIRMWARE_PLATFORM` — differs between `amd64` and `arm64`.

## Releases and automatic updates

- `uos-update.yml` runs daily, reads Ubiquiti's public firmware feed
  (`fw-update.ubnt.com`, product `unifi-os-server`, channel `release`) with
  `scripts/uos-latest.sh --check` and, when a new build appears, bumps `uos-version.env`,
  commits it and creates the GitHub release `v<UOS_VERSION>`.
- `docker.yml` builds on every pull request (no push) and on release, manual dispatch or
  a merged Dependabot Docker PR. It builds both architectures natively, runs
  `scripts/smoke-test.sh` against each build and pushes on release: per-arch tags
  `<version>-<arch>-<build>`, `<version>-<arch>`, `<arch>` and the shared manifests
  `<version>` and `latest`.

Tags: `latest`, `6.0.24`, `6.0.24-amd64`, `6.0.24-arm64`, `amd64`, `arm64`.

## Limitations

- **No SNMP.** `snmpd.service` is masked out of the image — it binds UDP 161, but the
  configuration file its drop-in points at is not part of Ubiquiti's payload. Nothing
  listens on port 161 and the console's SNMP page cannot start it.
- **`/var/opt/unifi/tmp` is a plain directory**, not a 64 MB tmpfs. Upstream mounts a tmpfs
  there from `/usr/sbin/unifi-network-service-helper`; that mount was the last operation
  needing `CAP_SYS_ADMIN`, and nothing depends on it being a tmpfs.
- **`/data/audit` never becomes immutable.** UniFi's audit protection calls `chattr`/`lsattr`,
  which are not part of the UOS payload, so the `+a` attribute is never applied — with or
  without capabilities.
- **systemd's unit sandboxing does not apply** inside the container (see the isolation note
  above).
- **Distro timers are masked.** `apt-daily*`, `dpkg-db-backup*` and `fstrim*` belong to a
  distribution that is not updated in place inside a container, and `smartmontools` /
  `networkd-dispatcher` wait for hardware and a `systemd-networkd` that a container does not
  have.

## Troubleshooting

- **Container restarts / units failed** — `docker exec unifi-os systemctl --failed` and
  `docker compose logs unifi-os`. A healthy container reports `systemctl is-system-running`
  as `running`, with no failed units.
- **Container exits immediately** — the read-write bind of `/sys/fs/cgroup` is missing;
  systemd cannot create its cgroup hierarchy without it.
- **`Failed to remount root directory as MS_SLAVE: Permission denied`** — `cap_add: SYS_ADMIN`
  was added without `security_opt: apparmor:unconfined`. Drop the `cap_add`: the image needs
  no capabilities.
- **`password authentication failed` for a UniFi OS role** — the role in the external
  PostgreSQL was created with a different password than `PGPASSWORD`; re-run the role
  bootstrap from [PostgreSQL setup](#postgresql-setup):
  `docker compose exec -T postgres sh /docker-entrypoint-initdb.d/10-unifi-os.sh`.
- **PostgreSQL 15+** — not supported, the Network service fails on start. Use PostgreSQL
  14.
- **Devices stay offline** — 8080/tcp, 10001/udp and 3478/udp have to be reachable from
  the devices, and `UOS_SYSTEM_IP` has to name an address they can reach.

## Credits

- Ubiquiti for UniFi OS Server and its public firmware feed
- The Docker community projects that documented how UniFi OS Server is put together —
  this image shares findings with them, not code

## License

MIT, see [LICENSE](LICENSE).
