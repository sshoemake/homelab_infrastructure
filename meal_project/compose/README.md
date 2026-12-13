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

The deploy helper also exports `MEAL_PROJECT_IMAGE` and `MEAL_PROJECT_VERSION`
for the production overlay. Both are required; running Compose manually without
them fails closed instead of resolving to an empty image reference.

## Validate paths before deploying

```bash
./meal_project/compose/deploy.sh --check
```

Validates the Compose files, the separate Traefik configuration, and the
environment templates without Docker, `flock`, or a TTY. This catches broken
path constants before touching production. Add `--host` on the M2 to also
require `.env.prod` and `traefik/.env`. The repository-wide
`./scripts/check.sh` runs this along with syntax, ShellCheck, and Python checks.

For the full host validation, including Compose interpolation for both the
production and smoke stacks, run `./scripts/sanity-check.sh --host` from the
repository root.

## Deploy a release

Run from the repository root:

```bash
./meal_project/compose/deploy.sh v2.4.0
```

The script verifies the release digest, backs up PostgreSQL, runs migrations,
recreates only `web`, and checks the public HTTPS endpoint. It also asserts that
`/api/v1/version/` reports the exact release tag, so a stale container or proxy
cannot pass validation. The default release deploy does not change the
PostgreSQL image and does not restart Traefik (use `--traefik` for a Traefik
upgrade).

Modes that change production ask for confirmation before doing so. Pass `--yes`
to skip the prompt; when stdin is not a TTY (for example under cron),
confirmation is skipped automatically. `--smoke` is isolated from production and
does not prompt.

```bash
./meal_project/compose/deploy.sh v2.4.0 --yes
```

## Automatic release deploys

The M2 poller in [`deploy/poll.sh`](../../deploy/poll.sh) checks for new
Meal_Project release tags every two minutes. For each strictly newer `vX.Y.Z`
tag it runs this same deploy helper with `--yes`, then verifies the public
version endpoint. See [Release Deploys](../../deploy/README.md).

Infrastructure releases use the same poller. When an infrastructure tag changes
`meal_project/`, `deploy/converge.sh` re-runs this helper with the currently
deployed `CURRENT_TAG` from `deploy.state`, so configuration changes can be
applied without changing the application release.

A failed release is blocked from automatic retries so the poller cannot loop.
After fixing the release, clear the block on the M2:

```bash
./deploy/poll.sh --clear-block meal
```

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

PostgreSQL is pinned by minor version in `.env.prod`. Pass the target version to
`--db-upgrade`, and the script updates `POSTGRES_VERSION` as part of the
upgrade:

```bash
./meal_project/compose/deploy.sh --db-upgrade 18.8
```

Omit the version to apply whatever is already pinned:

```bash
./meal_project/compose/deploy.sh --db-upgrade
```

The mode:

- validates the target `X.Y` version and, when supplied, updates
  `POSTGRES_VERSION` in `.env.prod`,
- refuses a major-version change (major upgrades require `pg_upgrade` and are
  not automated),
- writes and validates a custom-format backup under `~/backups/meal_project/`,
- recreates only `db`, waits for it to become healthy, and confirms the running
  `server_version`,
- on failure restores `POSTGRES_VERSION` to the running version and recreates
  the previous `db`,
- leaves `web` running; Django reconnects on the next request.

Normal `deploy.sh vX.Y.Z` runs do not recreate PostgreSQL. A new
`POSTGRES_VERSION` therefore takes effect only when `--db-upgrade` runs (or the
`db` service is recreated manually). The update checker keeps reporting the
minor update until that happens.

If automatic rollback cannot be verified, the script reports that manual
recovery is required. The validated backup can be restored with the scripts in
[`backups/meal_project/`](../../backups/meal_project/).

## Upgrade Traefik

Traefik is a separate Compose project. The `--traefik` mode upgrades it without
touching the Meal Project stack. Pass the target `vX.Y.Z` version (keep the `v`
prefix), and the script updates `TRAEFIK_VERSION` in `traefik/.env` as part of
the upgrade:

```bash
./meal_project/compose/deploy.sh --traefik v3.8.1
```

Omit the version to apply whatever is already pinned in `traefik/.env`:

```bash
./meal_project/compose/deploy.sh --traefik
```

The mode:

- validates the target version and, when supplied, updates `TRAEFIK_VERSION` in
  `traefik/.env`,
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

Add `--yes` to skip the confirmation prompt for unattended use.

Upgrade backups are intentionally local-only. Offsite recovery relies on the
age-encrypted archive of the live `traefik/.env` and `traefik/data/acme.json`
created by [`backups/remote/sync.sh`](../../backups/remote/sync.sh), plus the
tracked Compose, static, and dynamic configuration in Git.

## Update monitoring

`updates/update_check.sh` reports PostgreSQL when a newer `18.x` tag is
published. It is scoped to the current major on purpose: a new major requires a
planned `pg_upgrade`, not a drop-in image change.
