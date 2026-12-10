# Automatic Updates

Applies a narrow, version-bounded set of updates after the daily monitoring
check. Everything outside the policy stays informational and is reported in the
daily email for manual review.

The orchestrator only calls the existing guarded deploy paths. Each of those
takes its own backup, verifies the new image, and rolls back automatically on
failure. This directory adds selection, ordering, health gating, and
notification; it does not reimplement deployment.

## Policy

Each service has a configurable maximum automatic update level. The running
version defines the comparison point, so a manual upgrade to a new minor or
major moves the automatic window with it.

| Level | Automatic change | Example |
|---|---|---|
| `none` | Never | — |
| `patch` | Same major.minor | `v3.8.1` → `v3.8.5` |
| `minor` | Same major | `v3.8.1` → `v3.9.0` |
| `major` | Any newer release | `v3.8.1` → `v4.0.0` |

Defaults:

| Service | Level | Automatic | Manual review |
|---|---|---|---|
| Traefik | `patch` | Patch releases within the running major.minor | Any `3.9.x`+ or `v4.x` |
| Portainer | `minor` | Minor and patch releases within the running major | Any `3.x.x`+ |
| Home Assistant | `none` | Never | Always |
| Meal_Project | `none` | Never | Always |
| PostgreSQL | `none` | Never | Always |

The levels are set in [`auto-update.conf`](auto-update.conf) and applied by
[`../updates/update_policy.py`](../updates/update_policy.py). To allow Traefik
minor updates, change one line:

```ini
Traefik_level=minor
```

The daily report tags each available update as `Patch`/`Minor`/`Major` and
`AUTO`/`MANUAL` so the configured behavior is visible.

## Daily flow

```text
cron 15:00 UTC
  └─ updates/daily_cycle.sh
       ├─ updates/daily_report.sh        # health + available updates email
       └─ auto-update/auto-update.sh --apply
```

The daily report stays read-only. The updater runs afterward, so a change in
one does not hide a failure in the other. On non-action days the updater logs a
plan and exits quietly.

## Usage

Plan only (default, no changes):

```bash
./auto-update/auto-update.sh
./auto-update/auto-update.sh --plan --json
```

Apply eligible updates:

```bash
./auto-update/auto-update.sh --apply
```

Validate configuration without Docker or network access (used by CI):

```bash
./auto-update/auto-update.sh --check
```

Exit codes: `0` for a clean plan or successful applies, `1` when an update
fails or the update check cannot run.

## Apply behavior

1. Reads `updates/update_check.py --json`.
2. Selects `UPDATE_AVAILABLE` results that the policy marks automatic and that
   are enabled in `auto-update.conf`.
3. Requires the service to be `HEALTHY` before changing it.
4. Applies Portainer first, then Traefik.
5. Requires the service to be `HEALTHY` again after the update.
6. Stops at the first failure. The deploy script's own rollback handles the
   individual service.
7. Sends one short email only when it applied or failed something.

A file lock (`~/.local/state/homelab/auto-update.lock`) prevents overlapping
runs.

## Configuration

[`auto-update.conf`](auto-update.conf):

| Key | Default | Purpose |
|---|---|---|
| `enabled` | `1` | Set to `0` to make apply runs plan-only |
| `services` | `Portainer Traefik` | Services the orchestrator may change |
| `Traefik_level` | `patch` | Maximum automatic Traefik change |
| `Portainer_level` | `minor` | Maximum automatic Portainer change |
| `notify` | `1` | Send the updater's own email on action/failure days |
| `deploy_timeout_minutes` | `30` | Per-service deploy timeout |

`<Service>_level` keys accept `none`, `patch`, `minor`, or `major`. A service
without a level key is treated as `none`. Invalid values fail `--check` and are
treated as manual at runtime.

## Logs

- `~/.local/state/homelab/auto_update.log` — updater actions and skips
- `~/.local/state/homelab/daily_cycle.log` — wrapper start/finish and exit codes
- `~/.local/state/homelab/daily_cycle_cron.log` — cron stdout/stderr
- `~/.local/state/homelab/notifications.log` — email delivery

## Manual review

The daily report still lists every available update. When a service is outside
the policy, open the relevant service guide and follow its normal upgrade
procedure:

- [Portainer](../portainer/README.md)
- [Traefik](../traefik/DEPLOYMENT.md)
- [Home Assistant](../homeassistant/compose/README.md)
- [Meal_Project](../meal_project/compose/README.md)
