# 0002 — Opt-in External MongoDB, Embedded MongoDB Stays the Default

- **Status:** accepted
- **Date:** 2026-12-29
- Partially supersedes [0001](0001-external-postgres-and-rabbitmq.md), which rejected
  externalising MongoDB outright.

## Context

ADR 0001 kept UniFi Network's MongoDB inside the image: the console of UniFi OS Server 6.0.24
has a *"Use External MongoDB Server"* switch under Network < 11.0.0 with the supervisor
present, but all it does is write one `MONGO_CONNECTION_OVERRIDE=<uri>` line into
`/var/lib/unifi/env-overrides` and restart `unifi.service`. It does not stop the embedded
`unifi-mongodb.service`, it does not migrate data, it does not validate the URI — and it
rewrites `localhost`/`127.0.0.1` to `host.docker.internal`, a name that only resolves on
Docker Desktop. In a container that switch is therefore a trap rather than a feature.

Two further facts from the payload make a real, opt-in external MongoDB cheap to support:

- `unifi.service` has a drop-in (`/usr/lib/systemd/system/unifi.service.d/unifi-mongodb.conf`)
  with `Requires=unifi-mongodb.service` and `After=unifi-mongodb.service`. The unit must
  stay *startable*; masking it makes `unifi.service` fail. A one-shot `/bin/true` stub with
  `RemainAfterExit=yes` — the pattern already used for PostgreSQL and RabbitMQ in this
  image — satisfies it and keeps the embedded `mongod` from running.
- Network reads `MONGO_CONNECTION_OVERRIDE` from its environment, and
  `unifi.service` already has `EnvironmentFile=-/var/lib/unifi/env-overrides`. Nothing else
  in UniFi OS Server uses MongoDB, so the whole feature is one key in that file plus the
  stubbed unit.

## Decision

Support an external MongoDB as an **opt-in**, keeping the embedded server as the default:

- **`EXTERNAL_MONGODB_URL`** (validated: `mongodb://` or `mongodb+srv://`, no whitespace,
  quotes or backslashes — the value ends up in a systemd `EnvironmentFile`). When set, the
  entrypoint appends `MONGO_CONNECTION_OVERRIDE=<uri>` to `env-overrides`.
- **Effective external MongoDB** is `EXTERNAL_MONGODB_URL` set *or* a `MONGO_CONNECTION_OVERRIDE`
  line in `env-overrides`, so the console toggle works too. The environment variable wins and
  is re-applied on every boot.
- **`/etc/systemd/system/unifi-mongodb.service` becomes the stub** while an external MongoDB
  is effective, and is removed again when the embedded database is the target, handing the
  unit back to upstream. The stub is a template in the image
  (`/usr/local/share/uos-docker/unifi-mongodb.service`), installed at run time, not a
  build-time unit. The `mongod` binaries and `/var/lib/unifi/db` stay in the image.
- **`host.docker.internal` in the URI is normalised to `127.0.0.1`** when the entrypoint
  writes the line, mirroring what the image already does for the console's discovery client.
- **`env-overrides` is merged, not rewritten.** The entrypoint replaces only the keys it
  owns (`UNIFI_MQ_ENABLED`, `UNIFI_POSTGRESQL_*`, `SPRING_RABBITMQ_*`) and keeps everything
  else — which is what makes the console's `MONGO_CONNECTION_OVERRIDE` *and* its
  `UNIFI_JVM_OPTS` survive a restart at all. (Before this change the file was rendered from
  scratch on every boot, dropping both.)
- **A reachability probe warns, never fails.** The URI's first host is probed for up to 30 s;
  the container boots either way, because Network retries on its own and the database may be
  a service the operator brings up later.

## Considered Options

- **Make the external MongoDB the default and drop the embedded one** — rejected: it would
  force a data migration on every existing user, and the embedded 3.6 is the only
  combination Ubiquiti validates for this payload.
- **Mask `unifi-mongodb.service` instead of stubbing it** — rejected: `unifi.service`
  `Requires=` it, so masking takes Network down. (Verified in the 6.0.24 payload.)
- **Let the console toggle do the work and document nothing** — rejected: the toggle neither
  stops the embedded `mongod` (two databases would diverge), nor migrates data, nor
  produces a URI that resolves in this container.
- **Ship `mongodump`/`mongorestore` in the image** — rejected: they are only needed once per
  migration; a `mongo:4.4` container on the same network does it, and mongodump 4.4 reads
  the embedded 3.6.23.
- **Remove `mongod` for a smaller image** — rejected: the feature is opt-in, and a
  migration path has to exist for installations that already carry an embedded database.

## Consequences

- An operator can now point Network at their own MongoDB (4.4 is the newest release
  Network 10 knows), keep it out of the container, and back it up with normal tooling.
- The image has one more run-time-managed unit and the entrypoint one more branch;
  `scripts/smoke-test.sh` asserts the template is shipped, that no stub is installed in the
  image and that `unifi-mongodb.service` is not masked, plus the two environment-validation
  error paths that are testable without a database.
- `env-overrides` is now a merge target, so foreign keys in it are honoured — including
  `UNIFI_JVM_OPTS`, which *replaces* the image default and has to keep
  `-Dunifi-os.server=true` or Network fails with `cpu.id missing from hardware`.
- The stub keeps the embedded `mongod` from starting at boot, but Network can still start
  it on its own for a few seconds (observed once after the switch, ~3 s, writing to
  `/var/lib/unifi/db`). `/var/lib/unifi/db` is therefore not a frozen copy of the last
  embedded database; the external server is the restore source.
