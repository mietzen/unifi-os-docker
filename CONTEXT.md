# Context: unifi-os-docker

unifi-os-docker publishes Ubiquiti's **UniFi OS Server** (UOS) installer payload as the
Docker image `mietzen/unifi-os`. The stateful backing services are not part of the image:
PostgreSQL and RabbitMQ run as external containers next to it, which is what makes the
image reproducible and its data independently backup-able.

## Glossary

- **UOS**: Ubiquiti's *UniFi OS Server* — the systemd-based operating system image that
  hosts UniFi Network, Identity and the console. Distributed as an installer binary on
  Ubiquiti's firmware feed, not as a container.
  _Avoid_: unifi-os-server image, UOS container

- **installer payload**: the OCI image (`uosserver:uosserver`) inside Ubiquiti's
  `unifi-os-server` installer binary — a self-extracting ELF with an embedded ZIP that
  contains `image.tar`, read with `unzip -p`. The `Dockerfile` unpacks it and turns its
  rootfs into the filesystem of `mietzen/unifi-os`.

- **pin**: the UniFi OS Server release the image is built from, recorded in
  `uos-version.env` (version plus installer URL and SHA256 for `amd64` and `arm64`).
  Changing the pin is the only way a new UOS version reaches the image.
  _Avoid_: version file, bump file

- **feed**: Ubiquiti's public firmware feed
  (`fw-update.ubnt.com`, product `unifi-os-server`, channel `release`) — the source of
  truth for the latest release. `scripts/uos-latest.sh` reads it.

- **update check**: `scripts/uos-latest.sh --check`, the daily comparison of the feed
  against the pin. Exit code `10` means "the feed has a newer or republished build". A pin
  that is *newer* than the feed is not an update.

- **split-container design**: the decision to run UOS without the PostgreSQL server binaries
  of both majors — the embedded PostgreSQL 16 tree (server, loadable modules, share tree) and
  the PostgreSQL 14 server binaries; the *client* tools of both majors stay and the wrappers
  prefer the newer one — and without RabbitMQ/Erlang, and to point every UOS service at
  external `postgres:14` and `rabbitmq:3.13` containers instead. The embedded MongoDB stays.
  See `docs/adr/0001-external-postgres-and-rabbitmq.md`.

- **external MongoDB**: UniFi Network's database outside the container — opt-in via
  `EXTERNAL_MONGODB_URL`, or via the console's *Use External MongoDB Server* toggle that
  writes `MONGO_CONNECTION_OVERRIDE` into `env-overrides`. While it is in effect the
  embedded `unifi-mongodb.service` is replaced by a stub unit so no `mongod` runs inside the
  container; the `mongod` binaries stay in the image and the embedded database is the
  default. See `docs/adr/0002-optional-external-mongodb.md`.
  _Avoid_: remote mongo, mongo sidecar

- **`env-overrides`**: `/var/lib/unifi/env-overrides`, the `EnvironmentFile` of
  `unifi.service`. Shared between the entrypoint (PostgreSQL/RabbitMQ wiring, and
  `MONGO_CONNECTION_OVERRIDE` for an external MongoDB) and the console (the MongoDB toggle,
  `UNIFI_JVM_OPTS` for its memory limit). The entrypoint merges — it replaces only the keys
  it owns and keeps every other line.

- **stub unit**: a no-op systemd unit (`ExecStart=/bin/true`, `RemainAfterExit=yes`) that
  replaces an embedded service the split-container design removed, so upstream's `Wants=`
  links still resolve.

- **masked unit**: a unit symlinked to `/dev/null` so systemd can never start it —
  `getty@tty1` plus the units a container cannot use (`snmpd`, `smartmontools`,
  `networkd-dispatcher`, `apt-daily*`, `dpkg-db-backup*`, `fstrim*`), with the `*.wants`
  links that pulled them in removed. Masking them is hygiene; what lets the image run
  without `privileged` or any capability is the disabled tmpfs mount in
  `unifi-network-service-helper`.
  _Avoid_: disabled unit, deleted unit

- **entrypoint chain**: our `/usr/local/bin/uos-entrypoint` renders the external service
  configuration and then execs upstream's `/root/uos-entrypoint.sh`, which execs
  `/sbin/init`.

- **smoke test**: `scripts/smoke-test.sh`, the CI check of every build. It asserts the
  container interface (entrypoint chain, pinned platform, the PostgreSQL client tools and
  the removed servers, the goapp schema grant, stub units, masked units) without starting
  any backing service. Distinct from the manual end-to-end boot test with real PostgreSQL
  and RabbitMQ containers.
  _Avoid_: integration test, e2e test
