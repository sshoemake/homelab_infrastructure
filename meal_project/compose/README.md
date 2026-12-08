# Meal Project deployment

This directory holds the production Compose configuration and deployment helper
for Meal Project. Application code, CI, and releases live in the
[Meal_Project repository](https://github.com/sshoemake/Meal_Project).

## Files

| File | Purpose |
|---|---|
| `deploy.sh` | Deploy a release, roll back, smoke-test, upgrade PostgreSQL, or upgrade Traefik |
| `docker-compose.yml` | Base services: PostgreSQL and its data volume |
| `docker-compose.prod.yml` | Production overlay: web image, Traefik, internal network |
| `docker-compose.smoke.yml` | Disposable pre-deploy smoke environment |
| `.env.example` | Template for the untracked `.env.prod` |

## Configuration

Create `.env.prod` from `.env.example` on the host and fill in the secrets. It
is untracked and must include the pinned PostgreSQL image version:

```dotenv
POSTGRES_VERSION=18.7
```

Existing hosts must add `POSTGRES_VERSION` to their current `.env.prod` before
the next deploy; only `.env.example` is tracked in Git. Compose fails closed if
`POSTGRES_VERSION` is missing, so a deploy cannot silently fall back to a
floating tag.

## Deploy a release

Run from the repository root:

```bash
./meal_project/compose/deploy.sh v2.4.0
```

The script verifies the release digest, backs up PostgreSQL, runs migrations,
recreates only `web`, and checks the public HTTPS endpoint. The default release
deploy does not change the PostgreSQL image and does not restart Traefik (use
`--traefik` for a Traefik upgrade).

## Roll back

```bash
./meal_project/compose/deploy.sh --rollback
```

This returns to the release recorded in `deploy.state`. The database backup
created before the deploy remains in `~/backups/meal_project/`.

## Smoke test (optional)

```bash
./meal_project/compose/deploy.sh --smoke v2.4.0
```

This pulls the release image, verifies its digest, starts a throwaway PostgreSQL
container, runs migrations, and boots the real image with production settings on
`127.0.0.1:8001`. It never touches production and tears itself down when done.
Override the port with `MEAL_PROJECT_SMOKE_PORT`.

## Upgrade PostgreSQL

PostgreSQL is pinned by minor version in `.env.prod`. Change
`POSTGRES_VERSION`, then apply it:

```bash
./meal_project/compose/deploy.sh --db-upgrade
```

The mode:

- reads the target image from the Compose configuration,
- refuses a major-version change (major upgrades require `pg_upgrade` and are
  not automated),
- writes and validates a custom-format backup under `~/backups/meal_project/`,
- recreates only `db`, waits for it to become healthy, and confirms the running
  `server_version`,
- leaves `web` running; Django reconnects on the next request.

Normal `deploy.sh vX.Y.Z` runs do not recreate PostgreSQL. A new
`POSTGRES_VERSION` therefore takes effect only when `--db-upgrade` runs (or the
`db` service is recreated manually). The update checker keeps reporting the
minor update until that happens.

If the new image fails to start, the data volume is unchanged. Set
`POSTGRES_VERSION` back to the previous minor, then recreate `db`:

```bash
docker compose \
  --project-directory meal_project \
  --env-file meal_project/compose/.env.prod \
  -p compose \
  -f meal_project/compose/docker-compose.yml \
  -f meal_project/compose/docker-compose.prod.yml \
  up -d --no-deps db
```

The backup can also be restored with the scripts in
[`backups/meal_project/`](../../backups/meal_project/).

## Upgrade Traefik

Traefik is a separate Compose project. The `--traefik` mode upgrades it to the
version pinned in `traefik/.env` without touching the Meal Project stack.

Set `TRAEFIK_VERSION` in `traefik/.env` (keep the `v` prefix):

```dotenv
TRAEFIK_VERSION=v3.8.1
```

Then run from the repository root:

```bash
./meal_project/compose/deploy.sh --traefik
```

The mode:

- validates the Traefik Compose configuration and requires the existing
  `traefik` container to be running,
- copies `docker-compose.yml`, `traefik.yml`, `dynamic/`, `.env`, and
  `data/acme.json` to `~/backups/traefik/<timestamp>/`,
- retains the five most recent backups (`TRAEFIK_BACKUP_KEEP`),
- pre-pulls the running image and the target image and checks the target
  platform,
- recreates only `traefik` and confirms `traefik version` reports the target,
- automatically restores the previous image and `.env` value if the upgrade
  fails.

Upgrade backups are intentionally local-only. Offsite recovery relies on the
age-encrypted archive of the live `traefik/.env` and `traefik/data/acme.json`
created by [`backups/remote/sync.sh`](../../backups/remote/sync.sh), plus the
tracked Compose, static, and dynamic configuration in Git.

## Update monitoring

`updates/update_check.sh` reports PostgreSQL when a newer `18.x` tag is
published. It is scoped to the current major on purpose: a new major requires a
planned `pg_upgrade`, not a drop-in image change.
