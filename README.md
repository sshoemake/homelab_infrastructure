# Homelab Infrastructure

Configuration, deployment helpers, and operational automation for the home lab.

**Start here (new machine):** [SETUP.md](SETUP.md) — bootstrap a clean Linux
host into this infra (Portainer, Home Assistant, notifications, or all).

## Hosts

| Host | Role |
|---|---|
| Odroid M2 | Primary Docker host for Traefik, Portainer, Home Assistant, and application services; runs scheduled automation, backups, and the Ansible controller |
| ThinkCentre (`thinkc`) | Application hosting and supporting services |
| Odroid C5 | Supporting Linux host and remote backup destination |

## Services and automation

| Area | What it does | Documentation |
|---|---|---|
| Cloudflare DDNS | Updates the `sshoemake.com` DNS record when the home public IPv4 address changes; scheduled every five minutes on the M2 (bootstrappable profile) | [Cloudflare README](cloudflare/README.md) |
| Traefik | Reverse proxy and HTTPS certificate management for services on the M2 | [Traefik README](traefik/README.md), [deployment guide](traefik/DEPLOYMENT.md) |
| Portainer CE | Docker management UI, deployed from a versioned Compose configuration | [Portainer README](portainer/README.md) |
| Home Assistant | Docker Compose deployment using host networking and the existing persistent configuration directory | [Home Assistant Compose](homeassistant/compose/README.md), [backup guide](homeassistant/backup/README.md) |
| Meal Project | Docker Compose application deployment and PostgreSQL backup/restore tools | [Compose files and scripts](meal_project/compose/), [backup guide](backups/meal_project/README.md) |
| Backups | Weekly PostgreSQL backup, encrypted infrastructure configuration archive, and Home Assistant backup synchronization to the C5 | [Backup overview](backups/README.md), [remote backup guide](backups/remote/README.md) |
| Notifications | Email notifications for scheduled backup results (msmtp); can be bootstrapped via canonical config | [Notifications README](notifications/README.md) |
| Auto-updates | Applies eligible Traefik, Portainer, and Home Assistant updates within configurable levels after the daily check; everything else stays manual | [Auto-update README](auto-update/README.md) |
| Release deploys | Polls for new Meal_Project and infrastructure release tags every two minutes and deploys them through the verified release and converge helpers | [Release Deploy README](deploy/README.md) |
| OS updates | Ansible controller on the M2 applies weekly package upgrades to the fleet, one host at a time, with the M2 last and verified after any reboot | [Ansible README](ansible/README.md) |
| Cron | M2 schedules for DDNS, the weekly backup cycle, the daily monitoring/update cycle, release deploys, and weekly OS updates | [Cron README](cron/README.md) |

## Home Assistant

Home Assistant is managed from this repository using Docker Compose.

- Compose project: `homeassistant`
- Compose directory: `homeassistant/compose/`
- Persistent configuration: `/home/odroid/homeassistant/config`
- Local access: `http://192.168.0.112:8123`
- Remote access: `https://ha.sshoemake.com`
- Network mode: host
- Image: configured using a pinned image digest in the local `.env` file

The existing Home Assistant configuration remains outside the repository. Remote browser and iOS app access is routed through Traefik; deployment and recovery details are documented in [Home Assistant Remote Access Plan](homeassistant/REMOTE_ACCESS.md).

## Local configuration

`config/homelab.env.example` is the canonical (local-only) config template for bootstrap/render workflows. Copy it to `config/homelab.env` (gitignored), fill required values, then use `scripts/bootstrap.sh` or `scripts/render-homelab-env.sh` to render per-service files. See [SETUP.md](SETUP.md).

## Repository layout

- `auto-update/` — version-bounded automatic update orchestrator and its policy configuration
- `ansible/` — Ansible controller setup, inventory, weekly OS update playbook, and legacy opt-in plays
- `backups/` — PostgreSQL backup and restore scripts, remote encrypted sync, and weekly backup orchestration
- `cloudflare/` — Dynamic DNS script, runtime setup, and log rotation configuration
- `cron/` — M2 crontab configuration
- `deploy/` — Release-driven deployment poller and its configuration
- `homeassistant/` — Home Assistant Compose deployment and backup synchronization
- `meal_project/compose/` — Meal Project Compose configurations and deployment helpers
- `notifications/` — Backup notification script and mail configuration example
- `portainer/` — Portainer CE Compose configuration and deployment helper
- `scripts/` — Local validation helpers (`check.sh`, `sanity-check.sh`) and pre-commit workflow
- `traefik/` — Reverse proxy Compose configuration, static and dynamic settings, and deployment documentation

## Local validation

Run the repository checks before committing or deploying:

```bash
./scripts/check.sh
```

The script is read-only and needs no Docker. It runs `bash -n`, ShellCheck (when installed), Python syntax checks, whitespace and conflict-marker checks, executable-bit checks, and each deploy script's `--check` path preflight.

`--host` additionally requires the host-only `.env` files, so run it on the M2 rather than a fresh checkout:

```bash
./scripts/check.sh --host
```

Each deploy script exposes the path preflight directly:

```bash
./portainer/deploy.sh --check
./meal_project/compose/deploy.sh --check --host
./homeassistant/deploy.sh --check --host
```

Enable the tracked pre-commit hook once per clone:

```bash
git config core.hooksPath .githooks
```

### Full host sanity check

On the Docker host, run the wrapper to validate the checkout, host prerequisites, and every Compose stack:

```bash
./scripts/sanity-check.sh --host
```

It runs `scripts/check.sh --host --strict`, checks the required host commands, and runs `docker compose config --quiet` for Portainer, Meal Project production and smoke, Traefik, and Home Assistant. Add `--runtime` to also verify running containers and the local Portainer and Home Assistant endpoints.

On a fresh checkout without the host `.env` files:

```bash
./scripts/sanity-check.sh --repo
```

The default mode auto-detects host `.env` files and validates only the stacks that are present.

Pull requests run the same host-mode wrapper in GitHub Actions (`.github/workflows/ci.yml`), using copies of the tracked `.env.example` files.

ShellCheck is optional locally; install it with `brew install shellcheck` or `apt install shellcheck`. Use `--strict` to make a missing tool or any warning fatal.

## Backup architecture

The weekly backup cycle is orchestrated by:

```text
backups/run_weekly_backup.sh
```

It performs three operations in sequence:

1. Creates and validates a PostgreSQL custom-format backup of Meal_Project.
2. Synchronizes Meal_Project database backups and an age-encrypted archive of configured sensitive infrastructure files to the C5.
3. Synchronizes completed native Home Assistant backup archives to the C5 and verifies their SHA256 checksums.

The cycle stops if a required stage fails. One consolidated email reports the overall result.

### Backup destinations

| Backup | Local location | Remote location |
|---|---|---|
| Meal_Project PostgreSQL | `~/backups/meal_project/` | `/home/odroid/homelab_backups/meal_project/` |
| Encrypted infrastructure configuration | `~/backups/remote/` (see remote backup configuration) | `/home/odroid/homelab_backups/encrypted/` |
| Home Assistant archives | `/home/odroid/homeassistant/config/backups/` | `/home/odroid/homelab_backups/homeassistant/` |

Remote backups are stored on the C5 (`odroidc5.local`).

The Meal_Project backup script retains the 12 newest local weekly database dumps. Home Assistant manages its own local backup retention. Remote copies are not automatically deleted by the synchronization scripts.

A successful synchronization and checksum verification does not replace a full restore test. See the service-specific backup guides before performing recovery.

## Configuration and recovery

- Compose definitions, scripts, and operational documentation are maintained in Git.
- Live credentials and environment-specific settings stay in local `.env` files and are excluded from Git; tracked `.env.example` files document required settings.
- Runtime data and logs live outside the repository.
- Sensitive infrastructure configuration files are encrypted with age before remote transfer. The private age identity must be kept separately from both hosts.
- Home Assistant native backup archives are copied unchanged. Protect the Home Assistant backup credentials and recovery material separately.
- See the service-specific guides for deployment, backup, and recovery steps before rebuilding a host or removing a persistent Docker volume.
