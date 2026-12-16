# Home Assistant Compose Deployment

This directory contains the Docker Compose definition and image configuration for Home Assistant on the Odroid M2.

## Deployment design

Home Assistant is managed as its own Compose project:

```text
homeassistant
```

The Compose service uses:

- The official Home Assistant container image.
- A pinned image digest supplied through the local `.env` file.
- Host networking.
- `restart: unless-stopped`.
- The existing persistent configuration directory.

The Compose project does not move or recreate the existing Home Assistant configuration.

## Persistent configuration

The host directory (default):

```text
/home/odroid/homeassistant/config
```

is mounted into the container at:

```text
/config
```

For clean-machine bootstrap installs, the config directory is created under the
bootstrap user's home (for example `/home/<user>/homeassistant/config`) and
passed as `HA_CONFIG_DIR` by the bootstrap flow.

This directory contains Home Assistant's configuration, integrations, and backup archives. It remains outside the Git repository.

Do not delete, move, or replace this directory as part of a routine container update.

## Local access

Home Assistant remains accessible on the local network at:

```text
http://192.168.0.112:8123
```

The container uses host networking. Do not add Docker port mappings while `network_mode: host` is configured.

Remote access through Traefik and Cloudflare is a separate follow-on phase and is not configured by this Compose project.

## Configuration

The tracked `.env.example` documents the required settings.

Create the local environment file if it does not already exist:

```bash
cd ~/homelab_infrastructure/homeassistant/compose
cp .env.example .env
chmod 600 .env
```

The local `.env` file is excluded from Git.

| Variable | Purpose |
|---|---|
| `HA_IMAGE` | Home Assistant image reference, pinned to a specific digest |
| `TZ` | Container timezone; currently `US/Arizona` |

The image digest is deliberately pinned. Do not change it to a floating image reference as part of routine maintenance.

## Inspect the Compose configuration

From this directory:

```bash
docker compose config
docker compose ps
```

Review the rendered configuration before applying changes.

## Start or recreate the service

After reviewing the configuration and confirming the intended image:

```bash
docker compose up -d
```

Check container status:

```bash
docker compose ps
```

Check recent logs:

```bash
docker compose logs --tail=100 homeassistant
```

Verify local access:

```bash
curl -I http://192.168.0.112:8123
```

Do not perform an image update simply by pulling `stable`. Update the pinned image digest deliberately and follow a backup and rollback plan.

## Update with the deploy helper

`../deploy.sh` performs a guarded update of the pinned image digest:

```bash
./homeassistant/deploy.sh preflight
./homeassistant/deploy.sh backup
./homeassistant/deploy.sh upgrade
```

| Command | Purpose |
|---|---|
| `status` | Show container state and the upstream update check |
| `backup` | Create a verified Home Assistant configuration backup |
| `preflight` | Check upgrade prerequisites without changing anything |
| `pull-test` | Pull and validate the target image without installing it |
| `upgrade` | Pull and install the target image |
| `recover` | Resume or roll back an interrupted upgrade transaction |

Without additional flags, the upgrade target comes from the upstream stable
image label. To install an exact version, pass the version and ARM64 digest
reported by the updater:

```bash
./homeassistant/deploy.sh pull-test \
  --target-version 2026.12.3 \
  --target-digest sha256:<64 hex characters>

./homeassistant/deploy.sh upgrade \
  --target-version 2026.12.3 \
  --target-digest sha256:<64 hex characters>
```

The pinned flags are also accepted by `preflight`. `upgrade` remains
non-interactive and safe to run from cron. Run
`./homeassistant/deploy.sh --help` for the full command list.

The backup and upgrade paths use `sudo` to preserve root-owned files, ACLs, and
xattrs in the configuration archive. The automation user on the M2 must have
passwordless sudo configured, or the daily automatic Home Assistant update will
fail at the pre-upgrade backup.

To validate repository paths and required files without Docker or a TTY, run
`./homeassistant/deploy.sh --check`. Add `--host` on the M2 to also require the
local `compose/.env`. The repository-wide `./scripts/check.sh` runs this along
with syntax, ShellCheck, and Python checks.

## Backup and recovery

Home Assistant's native backup archives are stored under the persistent configuration directory.

The separate synchronization script copies completed archives to the C5:

```text
../backup/sync.sh
```

See [Home Assistant Backup Synchronization](../backup/README.md).

The container deployment and the Home Assistant configuration are separate concerns. Recreating the container should not require replacing the persistent configuration directory.
