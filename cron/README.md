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
| Release-driven deployments | Every 2 minutes | `deploy/poll.sh` via `~/.local/bin/homelab-deploy-poll` |
| Weekly OS updates | Sunday 1:00 AM Arizona time (08:00 UTC) | `ansible/run.sh apply` |
| Post-reboot verification | At boot, only after a scheduled OS-update reboot | `ansible/post-reboot.sh` |

The daily cycle first sends the read-only monitoring email, then applies eligible
Traefik, Portainer, and Home Assistant updates within their configured levels.
Everything outside that policy stays in the report for manual review. The 10:00
PM start keeps Home Assistant restarts out of the morning and starts an hour
before the Sunday weekly backup. See
[Automatic Updates](../auto-update/README.md).

The release deploy poller checks GitHub release tags every two minutes. When a
new Meal_Project release appears, it runs the existing deployment helper, which
verifies the image digest, backs up PostgreSQL, runs migrations, recreates only
the web container, and checks the public health and version endpoints. When a
new infrastructure release appears, it runs `deploy/converge.sh` to check out
the tag, validate the host, and reconcile only the changed stacks. The poller
exits quietly when there is nothing to do, and records a failed release so it
cannot retry in a loop. See [Release Deploys](../deploy/README.md).

The weekly OS update job is separate from release deploys. It runs
`ansible/run.sh apply`, updates the remote hosts one at a time, updates the M2
last, and holds the deploy lock for the whole run so a release deploy or
container auto-update cannot overlap it. If the M2 needs a reboot, the runner
pauses release deploys and lets the scheduled reboot happen. The `@reboot`
entry then runs `ansible/post-reboot.sh`, which waits for Docker, checks the
services, sends a notification, and clears the pause only when the host is
healthy. See [Ansible Fleet Automation](../ansible/README.md).

Cron calls the stable wrapper `~/.local/bin/homelab-deploy-poll` rather than the
repository path. The wrapper uses the repository poller when it parses and passes
its read-only preflight, and falls back to the last-known-good copy in
`~/.local/share/homelab/deploy`, so a release that breaks `deploy/poll.py` cannot
also take out the poller that recovers it.
Install or refresh both with `./deploy/install.sh --crontab`.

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

Release deploy logs and state:

```text
~/.local/state/homelab/deploy.log
~/.local/state/homelab/deploy_cron.log
~/.local/state/homelab/deploy_state.json
~/.local/state/homelab/infra_deploy.state
```

Weekly OS update logs:

```text
~/.local/state/homelab/ansible_cron.log
~/.local/state/homelab/ansible_post_reboot.log
~/.local/state/homelab/ansible/<timestamp>_<check|apply>.log
~/.local/state/homelab/ansible/post_reboot_<timestamp>.log
~/.local/state/homelab/ansible/post_reboot_health_<timestamp>.log
```

See [Infrastructure Backup Overview](../backups/README.md) for backup stages, destinations, and verification.
