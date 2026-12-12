# Scheduled Tasks - Odroid M2

Cron jobs are maintained in this repository in:

```text
cron/odroidm2.crontab
```

## Current schedule

| Task | Schedule | Script |
|---|---|---|
| Cloudflare Dynamic DNS | Every 5 minutes | `cloudflare/run_ddns.sh` |
| Weekly infrastructure backup | Sunday 11:00 PM Arizona time (Monday 06:00 UTC) | `backups/run_weekly_backup.sh` |
| Daily monitoring and automatic updates | 10:00 PM Arizona time (05:00 UTC) | `updates/daily_cycle.sh` |
| Release-driven deployments | Every minute | `deploy/poll.sh` |

The daily cycle first sends the read-only monitoring email, then applies eligible
Traefik, Portainer, and Home Assistant updates within their configured levels.
Everything outside that policy stays in the report for manual review. The 10:00
PM start keeps Home Assistant restarts out of the morning and starts an hour
before the Sunday weekly backup. See
[Automatic Updates](../auto-update/README.md).

The release deploy poller checks GitHub release tags once a minute. When a new
Meal_Project release appears, it runs the existing deployment helper, which
verifies the image digest, backs up PostgreSQL, runs migrations, recreates only
the web container, and checks the public health and version endpoints. The
poller exits quietly when there is nothing to do, and records a failed release
so it cannot retry in a loop. See [Release Deploys](../deploy/README.md).

The weekly backup wrapper runs the Meal_Project PostgreSQL backup, remote synchronization, Home Assistant archive synchronization, and consolidated email notification.

## View current configuration

```bash
crontab -l
```

## Install repository configuration

After reviewing changes to the tracked crontab:

```bash
cd ~/homelab_infrastructure
crontab cron/odroidm2.crontab
```

Installing the crontab replaces the user's current crontab. Review the file before applying it.

## Verify installation

```bash
crontab -l
```

## Logs

Cloudflare DDNS log:

```text
~/homelab_infrastructure/cloudflare/cloudflare_ddns.log
```

Weekly backup logs:

```text
~/backups/meal_project/backup.log
~/backups/meal_project/remote_sync.log
~/backups/meal_project/backup_cycle.log
~/backups/homeassistant/remote_sync.log
```

Email notification log:

```text
~/.local/state/homelab/notifications.log
```

Daily monitoring and auto-update logs:

```text
~/.local/state/homelab/daily_report.log
~/.local/state/homelab/daily_cycle.log
~/.local/state/homelab/daily_cycle_cron.log
~/.local/state/homelab/auto_update.log
```

Release deploy logs:

```text
~/.local/state/homelab/deploy.log
~/.local/state/homelab/deploy_cron.log
~/.local/state/homelab/deploy_state.json
```

See [Infrastructure Backup Overview](../backups/README.md) for backup stages, destinations, and verification.
