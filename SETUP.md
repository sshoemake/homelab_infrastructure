# Setup (New Machine Inlet)

This guide is the starting point for a **clean Linux machine** with no existing
homelab checkout or controller setup. It takes a fresh host from "Linux is
installed" to a working local Docker host using this repository.

Supported clean-machine profiles today: `portainer`, `homeassistant`, `notifications`, `cloudflare` (`--all` applies portainer+homeassistant+notifications).

For the full service/automation map, see [README.md](README.md). For
fleet/controller operations (M2), see [ansible/README.md](ansible/README.md).

## Scope

The clean-machine bootstrap currently targets:

- baseline OS packages needed for this repo's tooling
- Docker Engine + Docker Compose plugin (official Docker apt repo)
- selected local service profiles:
  - `portainer` — Portainer CE (pinned compose deploy)
  - `homeassistant` — Home Assistant (host-network, local LAN access)
  - `notifications` — msmtp + mail config for infra email notifications
  - `cloudflare` — Cloudflare DDNS env + Python venv (schedule via cron separately)

Not configured by this bootstrap (do these later, per service docs):

- Traefik / TLS / public DNS routing
- Meal Project (prod compose is Traefik-coupled today)
- release deploy poller / cron / auto-updates
- backups, Cloudflare DDNS, Tailscale
- SSH hardening (opt-in/manual only)
- secrets/credentials (never committed)

## Supported baseline

- Debian/Ubuntu-based Linux host with `apt` and `sudo`
- `arm64`/`amd64` (Docker repo arch mapping included; tested target: Odroid C5/M2)
- network access to GitHub and Docker package/image registries
- a local admin user with sudo (any username is fine; examples use `odroid`)

> **User note:** The clean-machine bootstrap/Portainer flow works with any sudo
> user. Some existing fleet/M2 automation paths (Ansible inventory defaults,
> cron examples, and some docs) still assume the `odroid` user/home layout;
> making those paths fully generic is planned follow-up work.

## Quick start (clean machine)

### 1) Minimal manual prep (on the new machine)

Install the OS, configure hostname/network, and ensure your user has sudo.
Then install only the basics needed to clone the repo:

```bash
sudo apt update
sudo apt install -y git ca-certificates curl
```

### 2) Clone this repository

```bash
git clone https://github.com/sshoemake/homelab_infrastructure.git ~/homelab_infrastructure
cd ~/homelab_infrastructure
```

### 3) Run the bootstrap (local)

Pick a profile:

```bash
# Portainer only (default)
./scripts/bootstrap.sh --profile portainer

# Home Assistant only
./scripts/bootstrap.sh --profile homeassistant

# Notifications (msmtp) only
./scripts/bootstrap.sh --profile notifications

# Cloudflare DDNS only (M2/DNS host)
./scripts/bootstrap.sh --profile cloudflare

# All supported profiles (portainer + homeassistant + notifications)
./scripts/bootstrap.sh --all
# or: ./scripts/bootstrap.sh --profile portainer,homeassistant,notifications
```

Run this as the user you want to manage Docker/Portainer (that user must have
sudo). The bootstrap uses the current user (`$USER`/`$HOME`) for local paths and
Docker group membership.

The script will:

1. install required OS packages (`python3`, `python3-venv`, `python3-apt`, etc.)
2. create a local Ansible virtual environment (no existing controller required)
3. install Docker Engine + Compose plugin and enable the Docker service
4. add your current user to the `docker` group
5. create local `.env` files from `.env.example` **only when missing** (never overwrites)
6. deploy selected services using repo compose/deploy scripts

You may be prompted for your sudo password.

### 4) Verify

```bash
docker --version
docker compose version
docker ps --filter name=portainer
```

Access:

```text
Portainer:       https://<host-ip>:9443
Home Assistant:  http://<host-ip>:8123
```

On first launch, Portainer prompts for an initial admin user. Home Assistant
starts with a fresh config directory and shows its onboarding UI on first run.

If `docker ps` works only with `sudo`, log out and back in (or start a new SSH
session) so your user's `docker` group membership takes effect.

## Local config / `.env` files

This repo keeps runtime secrets and host-specific env files out of Git.

- **Committed:** `*.env.example` templates (safe defaults / required keys)
- **Created locally:** `*.env` files (ignored by Git)
- **Bootstrap behavior:** copies an example to `.env` only when the target file
  does not exist; it never overwrites an existing `.env`

### Canonical config (recommended)

For clean-machine/bootstrap workflows, use the canonical local config as the source of truth:

```bash
cd ~/homelab_infrastructure
cp config/homelab.env.example config/homelab.env
chmod 600 config/homelab.env
# edit config/homelab.env (local only; gitignored)
```

`scripts/bootstrap.sh` automatically renders per-service compatibility files from `config/homelab.env` (only for selected profiles) before applying Ansible. You can also render manually:

```bash
./scripts/render-homelab-env.sh --dry-run
./scripts/render-homelab-env.sh --only portainer,homeassistant,notifications
```

The renderer only fills keys that are explicitly set (non-empty) in `config/homelab.env`, preserves existing per-service file formats/locations, and never prints secret values. Existing real msmtp config at `~/.config/msmtp/config` is not overwritten.

Bootstrap-created/rendered local files (only when missing / only selected keys):

| File | Source | Notes |
|---|---|---|
| `portainer/compose/.env` | `portainer/compose/.env.example` | Pinned `PORTAINER_VERSION`. No secrets. |
| `homeassistant/compose/.env` | `homeassistant/compose/.env.example` | Pinned `HA_IMAGE` + `TZ`. No secrets. |
| `~/.config/msmtp/config` | rendered from `config/homelab.env` (SMTP_* keys) | Created only when SMTP values are set; chmod 600. Not overwritten if it already exists. |
| `cloudflare/.env` | `cloudflare/.env.example` | Rendered/created for DDNS credentials; chmod 600. No secrets committed. |

Home Assistant config/data (created if missing):

| Path | Purpose |
|---|---|
| `/home/<your-user>/homeassistant/config` | HA config volume (`/config` in container). Stays outside the repo. |

Before enabling other services, create their local `.env` files from the matching
examples and fill in required secrets locally (do not commit them):

- `traefik/.env` (Cloudflare/DNS challenge credentials)
- `homeassistant/compose/.env`
- `meal_project/compose/.env.prod`
- `backups/remote/.env` (or render via canonical config)
- Notifications SMTP: set `SMTP_*` in `config/homelab.env` and run `--profile notifications` (or render manually)
- Cloudflare DDNS: set `CLOUDFLARE_*` in `config/homelab.env` and run `--profile cloudflare` (or render manually)

See the service READMEs for exact requirements.

## Re-running / upgrades

Bootstrap is designed to be safe to re-run:

```bash
./scripts/bootstrap.sh --profile portainer
```

To change the Portainer version, edit `portainer/compose/.env` (local) and run:

```bash
./portainer/deploy.sh 2.45.3 --yes
# or: ./portainer/deploy.sh upgrade --yes
# or: ./portainer/deploy.sh --reconcile --yes
```

To manage Home Assistant after bootstrap:

```bash
./homeassistant/deploy.sh status
./homeassistant/deploy.sh reconcile
```

To configure/test notifications after bootstrap:

```bash
# ensure config/homelab.env has SMTP_FROM/SMTP_USER/SMTP_APP_PASSWORD/NOTIFY_TO set, then:
./scripts/render-homelab-env.sh --only notifications
./notifications/notify.sh success "homelab test" "Test OK"
```

`notify.sh` uses `NOTIFY_TO`, `MSMTP_ACCOUNT`, and `SMTP_PROVIDER` from `config/homelab.env` when available; ad-hoc environment variables override those values.

To configure/test Cloudflare DDNS after bootstrap:

```bash
# ensure CLOUDFLARE_API_TOKEN/ZONE_ID/RECORD_ID/RECORD_NAME are set in config/homelab.env, then:
./scripts/render-homelab-env.sh --only cloudflare
./cloudflare/run_ddns.sh
tail -n 20 ~/homelab_infrastructure/cloudflare/cloudflare_ddns.log
```

The bootstrap installs the Python venv and requirements but does not install cron automatically; use `cron/odroidm2.crontab` on the M2 when ready.

## Cleanup / uninstall

This removes bootstrap-installed service footprints from this repo while leaving
Docker/Python packages installed.

From the repo root:

```bash
cd ~/homelab_infrastructure

# Portainer (keeps portainer_data volume)
docker compose --project-directory portainer/compose --env-file portainer/compose/.env down

# Home Assistant
docker compose --project-directory homeassistant/compose --env-file homeassistant/compose/.env down

# Notifications (optional local config cleanup only; packages left installed)
# rm -f ~/.config/msmtp/config
```

Optional cleanup (destructive where noted):

```bash
# WARNING: deletes Portainer users/configuration/data.
docker volume rm portainer_data

# WARNING: deletes Home Assistant configuration/history if you remove this dir.
# The HA container can create root-owned files, so use sudo.
# sudo rm -rf /home/<your-user>/homeassistant

# Optional: remove local bootstrap-created env files
rm -f portainer/compose/.env homeassistant/compose/.env
# rm -f config/homelab.env  # local canonical config (contains secrets)

# Remove the local bootstrap Ansible venv created by scripts/bootstrap.sh
rm -rf ~/.local/share/homelab/bootstrap-venv

# Remove the repo clone if you no longer need it
cd ~
rm -rf ~/homelab_infrastructure
```

Notes:
- `docker compose down` does **not** remove the external `portainer_data` volume.
- Home Assistant config lives outside the repo under `/home/<your-user>/homeassistant/` (config at `.../homeassistant/config`). Keep it unless you want a full wipe; removal may require `sudo` because container-created files can be root-owned.
- Docker packages, Python packages, and docker group membership are intentionally left in place.

## Next steps (beyond Portainer)

Once Portainer is up, configure/deploy additional services using the existing
repo docs and deploy scripts:

- [Traefik](traefik/README.md) (reverse proxy / TLS)
- [Home Assistant](homeassistant/compose/README.md)
- [Meal Project](meal_project/compose/)
- [Backups](backups/README.md) and [Notifications](notifications/README.md)
- [Release deploys](deploy/README.md) (poller/converge)
- [Auto-updates](auto-update/README.md)
- [Cron](cron/README.md) (M2 schedules)

## Existing fleet / controller mode (M2)

The M2 can also act as an Ansible controller for the fleet (scheduled OS
updates, and opt-in legacy playbooks under `ansible/legacy/`). That flow is
separate from the clean-machine bootstrap and is documented in
[ansible/README.md](ansible/README.md).

## Troubleshooting

- **`sudo` password prompts:** expected. The bootstrap needs root for apt/Docker.
- **Docker permission denied:** log out/in after bootstrap so the `docker` group applies.
- **Unsupported OS/arch:** bootstrap currently supports apt-based distros and Docker arches mapped in `ansible/bootstrap.yml` (`amd64`, `arm64`, `armhf`).
- **Portainer deploy fails:** check `docker info`, then rerun `./portainer/deploy.sh status` / `./portainer/deploy.sh --check --host` from the repo root.
- **Home Assistant deploy fails:** check `docker ps`, `docker logs homeassistant --tail=100`, and confirm the config dir exists (`/home/<your-user>/homeassistant/config`).
- **Port already in use:** ensure ports `9443`/`8000` are free on the host.
