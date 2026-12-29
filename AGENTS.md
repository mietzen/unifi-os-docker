# AGENTS.md

## Project Overview

unifi-os-docker publishes Ubiquiti's **UniFi OS Server** (UOS) installer payload as the Docker image `mietzen/unifi-os` (Docker Hub). The image carries the UOS rootfs minus the PostgreSQL server binaries of both majors — the embedded PostgreSQL 16 tree (server, loadable modules, share) and the PostgreSQL 14 server binaries (the client tools of both majors stay, for the wrappers, which prefer 16) — and minus RabbitMQ/Erlang; those run as external `postgres:14` and `rabbitmq:3.13` containers, wired up by our entrypoint from environment variables. The embedded MongoDB that UniFi Network uses stays in the image and stays the default; `EXTERNAL_MONGODB_URL` (or the console's *Use External MongoDB Server* toggle) points Network at an external `mongo:4.4` instead and stubs the embedded unit out.

- **Build:** Docker image from Ubiquiti's official `unifi-os-server` installer (downloaded, SHA256-verified, unpacked at build time)
- **Platforms:** `linux/amd64`, `linux/arm64`
- **Version:** the UniFi OS Server version, pinned in `uos-version.env` — never hardcoded
- **License:** MIT

## Repository Structure

```
uos-version.env          # Pinned UOS release (version, installer URL + SHA256 per arch)
docker-compose.yml       # unifi-os + postgres:14 + rabbitmq:3.13-management
.env.example             # Passwords for the compose stack
postgres/
├── init.sh              # docker-entrypoint-initdb.d hook, renders init.sql
└── init.sql             # UOS roles and databases (idempotent)
scripts/
├── uos-latest.sh        # Firmware feed -> uos-version.env (--check / --write)
├── smoke-test.sh        # Image interface assertions, run by CI on every build
└── check-ulp-go-pg15.sh # Is the xorm "$1AND" template still in ulp-go-app?
Dockerfile               # Builds the image from the pinned installer payload
image/                   # Entrypoint, rootfs files and patches applied at build time
docs/                    # Architecture, ADRs, agent docs
.github/                 # Workflows, dependabot, platforms.json, issue templates
```

## CI/CD Architecture

### Workflows

| Workflow | Trigger | Purpose |
|----------|---------|---------|
| `docker.yml` | PR (any branch) / release published / manual dispatch / merged Dependabot docker PR | Build both architectures from the pinned installer, run the smoke test, push multi-arch manifests on release, dispatch or merged Dependabot docker PR |
| `uos-update.yml` | Daily schedule + manual dispatch | Check Ubiquiti's firmware feed, bump `uos-version.env`, create the GitHub release that triggers `docker.yml` |
| `auto-merge-dependabot.yml` | Dependabot PR opened | Enables auto-merge via GitHub App token |

`docker.yml` ends in a `Check-Build` gate that runs on `always()`: a failed `Setup`, `Build` or `Shared-Manifest` fails the run, and a `Setup` that was skipped on purpose — only legal for a closed pull request that is not a merged Dependabot docker PR — passes it.

### Dependabot

Watches two ecosystems:
- **docker** (`/`): base image of the `Dockerfile`, major updates ignored
- **github-actions** (`/.github/workflows`): all action version updates

### Release Process

**New UOS release** (automated):
1. `uos-update.yml` runs `scripts/uos-latest.sh --check`; exit code 10 means the feed has a newer or republished build
2. `--write` rewrites `uos-version.env`, the workflow commits it and creates the release `v<UOS_VERSION>`
3. `docker.yml` builds both architectures, smoke-tests each one and pushes `<version>`, `<version>-<arch>`, `<arch>` plus the shared manifests

**Rebuild without a new UOS version** (manual):
1. Dispatch `docker.yml` — it rebuilds the version currently pinned in `uos-version.env` and overwrites the tags

**Version format:** `vX.Y.Z` release tag → `X.Y.Z` Docker tag, always equal to `UOS_VERSION`. `docker.yml` refuses a release whose tag does not match `uos-version.env`.

### Docker Build

- **Platforms:** defined in `.github/platforms.json`, not hardcoded in the workflows (each platform names its native runner)
- **Tags per arch:** `{version}-{arch}-{build_nr}`, `{version}-{arch}`, `{arch}`
- **Shared manifests:** `{version}`, `latest`
- **Build args** (`docker build --build-arg`), all taken from `uos-version.env`:
  - `UOS_VERSION` — e.g. `6.0.24`, also baked into `/etc/uos-docker.env`
  - `UOS_INSTALLER_URL_AMD64`, `UOS_INSTALLER_SHA256_AMD64` — installer of the amd64 build
  - `UOS_INSTALLER_URL_ARM64`, `UOS_INSTALLER_SHA256_ARM64` — installer of the arm64 build
  - the `Dockerfile` picks the pair for its `TARGETARCH`; the build must fail on a checksum mismatch
- **Testing:** `scripts/smoke-test.sh <image> <uos-platform> <uos-version>`, with `<uos-platform>` being `linux-x64` or `linux-arm64`

## Testing

```bash
# Firmware feed handling, offline against a fixture
UOS_FEED_FILE=fixture.json ./scripts/uos-latest.sh --check     # 0 current, 10 update
UOS_FEED_FILE=fixture.json ./scripts/uos-latest.sh --write

# Image interface, against a locally built image
./scripts/smoke-test.sh mietzen/unifi-os:6.0.24-amd64-1 linux-x64 6.0.24

# Has upstream fixed the PostgreSQL 15 blocker yet? (10 = the template is still there)
./scripts/check-ulp-go-pg15.sh /path/to/rootfs/usr/sbin/ulp-go-app
```

The manual end-to-end test is a real boot: `postgres:14` + `rabbitmq:3.13-management` + the built image started with the repo's `docker-compose.yml` (`cgroup: host` plus a read-write `/sys/fs/cgroup` bind — no `privileged`, no `cap_add`), then check that `unifi-core`, `ulp-go`, `unifi-mongodb`, `unifi` and `nginx` reach `active`, that `systemctl is-system-running` reports `running` with no failed units and that `https://<container>:443` answers. It needs a Docker host that allows the cgroup bind and a few minutes of first-boot time, so it does not run in CI. That boot has been run on `amd64`; `arm64` is built from the same Dockerfile, patches and smoke test. The same boot with `EXTERNAL_MONGODB_URL` pointing at a `mongo:4.4` on the compose network is the check for the opt-in external MongoDB: `systemctl is-active unifi-mongodb.service` has to report `active (exited)`, no `mongod` process may run, and the external server's log has to show the account authenticating — a foreign key in `/var/lib/unifi/env-overrides` has to survive the restart too.

## Coding Conventions

- **Version:** never hardcoded — `uos-version.env` is the single source of truth, `scripts/uos-latest.sh` the only writer
- **Container interface:** env vars, volumes and ports are documented in `README.md`; both the entrypoint and the compose file must match that table
- **PostgreSQL:** 14 only. `ulp-go` breaks on 15+ (see `docs/adr/0003-postgresql-versions.md`), `postgres:14` is not bumped by Dependabot
- **Scripts:** POSIX shell or bash, no third-party tools (jq/curl are fine), must run on the bash 3.2 that ships with macOS
- **Workflows:** platform list in `.github/platforms.json`, build args from `uos-version.env`, shell blocks start with `set -euo pipefail`
- **Secrets:** GitHub App token (`secrets.APP_ID`, the numeric app ID, + `secrets.APP_PRIVATE_KEY`) for CI automation, `secrets.DOCKER_HUB_DEPLOY_KEY` + `vars.DOCKER_HUB_USERNAME` for Docker Hub
- **No homelab details:** no private hostnames, IPs, host paths or deployment notes in the repo

## Agent skills

### Issue tracker

Issues live as GitHub issues; use the `gh` CLI. See `docs/agents/issue-tracker.md`.

### Domain docs

One `CONTEXT.md` and `docs/adr/` at the repo root — read both before exploring the codebase.
