# Traefik

Traefik is the central reverse proxy for the homelab. It provides
HTTPS access to services running on the Odroid M2 and manages TLS
certificates through Let's Encrypt.

Traefik runs as an independent Docker Compose project so that
application deployments can be managed separately from the reverse
proxy.

## Architecture

- Host: Odroid M2
- LAN address: 192.168.0.112
- HTTP: port 80
- HTTPS: port 443
- Docker network: `traefik_public`
- Image version: `TRAEFIK_VERSION` in `.env` (defaults to `v3.6.5`)
- Certificate provider: Let's Encrypt
- DNS provider: Cloudflare

### Network overview

Traefik and web-facing application containers communicate through
the shared Docker network `traefik_public`.

Meal Project uses:
- `traefik_public` for reverse proxy access
- an `internal` network defined by its Compose project for private
  application/database communication

Home Assistant uses host networking and is accessed by Traefik
through the Odroid M2 host address.

Home Assistant remote access is documented in [Home Assistant Remote Access Plan](../homeassistant/REMOTE_ACCESS.md). The checked-in route templates live outside the mounted dynamic configuration directory. The M2 uses the public route; the LAN-restricted template is available for rollback.

Only Traefik needs to publish ports 80 and 443 to the host.

## Directory structure

```text
traefik/
├── docker-compose.yml
├── traefik.yml
├── .env
├── data/
│   └── acme.json
├── dynamic/
│   └── security-headers.yml
├── prepared/
│   ├── homeassistant.yml
│   └── homeassistant-public.yml
└── README.md

## Documentation

- [Deployment Guide](DEPLOYMENT.md) — Initial setup, configuration,
  deployment, validation, upgrade, and recovery procedures.
- Upgrade with the Traefik wrapper:
  `./traefik/deploy.sh vX.Y.Z` (updates `TRAEFIK_VERSION` in `traefik/.env`
  and rolls back automatically on failure). Omit the version to use the version
  already pinned in `.env`.
- Reconcile configuration-only changes without changing the pinned image:
  `./traefik/deploy.sh --reconcile --yes`. Infrastructure releases call this
  automatically through `deploy/converge.sh`.
- Manual upgrade steps remain documented under
  [Upgrading Traefik](DEPLOYMENT.md#upgrading-traefik-manual-pinned-image).
