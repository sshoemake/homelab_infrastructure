# Ansible Fleet Automation

Ansible manages Linux hosts in the homelab. There are two supported entry
points:

- **New/clean machine (local bootstrap):** clone this repo on the target host
  and run `./scripts/bootstrap.sh` to install Docker and deploy selected local
  services (`portainer`, `homeassistant`, `notifications`, `cloudflare`; `--all` = portainer+homeassistant+notifications). See [../SETUP.md](../SETUP.md).
- **Existing fleet controller (M2):** a pinned venv on the M2 runs the scheduled
  OS update play across the fleet once a week.

Legacy Docker/Portainer/Apache/hardening playbooks have been moved to
`ansible/legacy/` and are opt-in only (not scheduled). The only scheduled
Ansible path is `update-os.yml`.

## What runs weekly

`update-os.yml`:

1. Refreshes the apt cache and applies safe package upgrades.
2. Reboots a remote host when `/var/run/reboot-required` exists.
3. Updates the M2 last.
4. If the M2 needs a reboot, schedules a detached reboot and pauses release
   deploys.
5. `post-reboot.sh` waits for Docker, runs the health checks, notifies, and
   clears the pause.

Remote hosts are updated with `serial: 1` and `max_fail_percentage: 0`, so one
failing host stops the rollout before the next host or the M2.

## Layout

```text
ansible/
  ansible.cfg                 Controller configuration
  inventory                   Control and remote groups
  requirements.txt            Controller Python requirements
  collections/requirements.yml
  setup.sh                    Create the venv and validate the playbooks
  run.sh                      Lock, run, log, and notify
  post-reboot.sh              @reboot health check for a scheduled M2 reboot
  update-os.yml               Weekly OS updates (scheduled)
  site.yml                    Safe default entry point (imports update-os.yml)
  bootstrap.yml               Local bootstrap playbook (Docker + selected services)
  legacy/                     Opt-in legacy playbooks/roles (not scheduled)
  files/                      Static files
```

## Controller setup

Run this on the M2 after the first release containing `ansible/` has converged:

```bash
cd ~/homelab_infrastructure
./ansible/setup.sh
```

The script creates the venv at:

```text
~/.local/share/homelab/ansible/venv
```

and installs `ansible-core` plus the `devsec.hardening` and `community.docker`
collections. The venv lives outside the repository so a release checkout cannot
disturb it. Re-run `setup.sh` after changing `requirements.txt` or the
collection requirements.

The M2 needs `python3-venv`, `flock`, `timeout`, and `ssh`:

```bash
sudo apt install python3-venv
```

## Host prerequisites

The controller uses a dedicated key, not the Git or backup keys.

```bash
ssh-keygen -t ed25519 -f ~/.ssh/homelab_ansible -N ""
```

Add `~/.ssh/homelab_ansible.pub` to `authorized_keys` on `odroidc5` and
`thinkc`. The M2 is managed over a local connection, so it does not need the
key for itself.

Verify SSH and host-key trust from the M2:

```bash
ssh -i ~/.ssh/homelab_ansible odroid@odroidc5.local true
ssh -i ~/.ssh/homelab_ansible odroid@thinkc.local true
```

The first connection adds the fingerprints to `~/.ssh/known_hosts` after you
verify them. `host_key_checking` is enabled, so unattended runs depend on this
step.

Verify passwordless sudo on the remote hosts:

```bash
ssh -i ~/.ssh/homelab_ansible odroid@odroidc5.local 'sudo -n true'
ssh -i ~/.ssh/homelab_ansible odroid@thinkc.local 'sudo -n true'
```

If sudo prompts, add a drop-in such as `/etc/sudoers.d/90-ansible`:

```text
odroid ALL=(ALL) NOPASSWD:ALL
```

The M2 already has passwordless sudo for the release deploy tooling. Confirm
the remote hosts are Debian or Ubuntu before the first apply:

```bash
./ansible/run.sh check
```

## Inventory

`inventory` defines two groups:

| Group | Hosts | Connection |
|---|---|---|
| `control` | `odroidm2` | local |
| `remotes` | `odroidc5.local`, `thinkc.local` | SSH |

The M2 is never SSH'd to itself. It is also updated last, after the remotes
succeed.

The remote names use mDNS, which the existing backup scripts already rely on
from the M2. Replace them with DHCP reservations or static addresses later if
you want to remove that dependency.

## Running manually

```bash
# Read-only check with --check --diff
./ansible/run.sh check

# Apply updates
./ansible/run.sh apply

# Limit to one host
./ansible/run.sh check --limit odroidc5.local
./ansible/run.sh apply --limit odroidc5.local
```

`run.sh` holds `~/.local/state/homelab/deploy.lock` exclusively for the whole
run. The release poller takes that lock exclusively and the container
auto-updater takes it shared, so both skip automatically while OS updates run.
No separate maintenance mode is required.

Optional overrides:

```bash
# Upgrade mode: safe (default), full, or dist
./ansible/run.sh apply -e os_update_upgrade=full

# Do not reboot any host automatically
./ansible/run.sh apply -e os_update_reboot_enabled=false
```

With automatic reboot disabled, the M2 still records that a reboot is
required. The success email says so, and the marker remains at
`~/.local/state/homelab/ansible/reboot_required` until the next apply run.
Reboot the M2 manually and confirm services with `./updates/health.sh`.

A `check` run never creates, clears, or changes the reboot markers or the
deploy pause.

## Weekly schedule

Installed through `cron/odroidm2.crontab`:

```cron
# Sunday 1:00 AM Arizona time (08:00 UTC)
0 8 * * 0 /home/odroid/homelab_infrastructure/ansible/run.sh apply >> /home/odroid/.local/state/homelab/ansible_cron.log 2>&1

@reboot /home/odroid/homelab_infrastructure/ansible/post-reboot.sh >> /home/odroid/.local/state/homelab/ansible_post_reboot.log 2>&1
```

Install or refresh it with `./deploy/install.sh --crontab`, or let the next
infrastructure release converge it.

The window avoids the daily cycle (05:00 UTC) and the weekly backup
(Monday 06:00 UTC).

## M2 reboot behavior

A reboot of the control host kills the running play, so the M2 does not reboot
inside the play. Instead:

1. The control play writes `~/.local/state/homelab/ansible/reboot_pending`.
2. It schedules `/sbin/shutdown -r +2`.
3. `run.sh` sees the marker, creates `~/.local/state/homelab/deploy.pause`, and
   sends the success notification.
4. The M2 reboots.
5. The `@reboot` entry runs `post-reboot.sh`, which waits up to five minutes
   for Docker, runs `updates/health.sh` with retries, notifies, removes the
   marker, and clears the pause only when health passes.

If the health check fails, the pause stays in place so the release poller does
not deploy onto a degraded host. Fix the service, then:

```bash
./deploy/poll.sh --resume
```

If a scheduled reboot is cancelled, the marker and pause remain. The next
`scheduled run` clears them before applying updates. They can also be removed
manually:

```bash
rm -f ~/.local/state/homelab/ansible/reboot_pending
./deploy/poll.sh --resume
```

## Logs

```text
~/.local/state/homelab/ansible/<timestamp>_<check|apply>.log
~/.local/state/homelab/ansible/post_reboot_<timestamp>.log
~/.local/state/homelab/ansible/post_reboot_health_<timestamp>.log
~/.local/state/homelab/ansible_cron.log
~/.local/state/homelab/ansible_post_reboot.log
```

Logs older than 120 days are removed when `run.sh` starts.

## Adding a host

1. Add the host to the `remotes` group in `inventory`.
2. Add the controller public key to the host's `authorized_keys`.
3. Confirm passwordless sudo and `/usr/bin/python3`.
4. Connect once from the M2 to populate `known_hosts`.
5. Validate:

```bash
./ansible/run.sh check --limit newhost.local
```

## Disaster fallback

If the M2 is unavailable, run the same playbook from the Mac. The playbooks
are portable; only the controller venv and SSH key location differ. Point
`--private-key` at a key that can reach the hosts and override the control
host connection if needed. This is also the intended path for rebuilding the
M2 itself.

## Legacy playbooks

`install-docker.yml`, `install-docker-v2.yml`, `install-portainer.yml`,
`install_apache.yml`, `remove_apache.yml`, and `hardening-os-ssh.yml` are
copied for continuity but are not scheduled. Run them deliberately with
`ansible-playbook`. `site.yml` imports only `update-os.yml` so the default
entry point cannot trigger a dist-upgrade or an Apache change.

## Troubleshooting

| Symptom | Likely cause |
|---|---|
| `Ansible venv not found` | Run `./ansible/setup.sh` on the M2 |
| `Host key verification failed` | Connect once interactively from the M2 to populate `known_hosts` |
| `Missing sudo password` | Add passwordless sudo for `odroid` on the remote host |
| `Could not acquire ... deploy.lock` | A release deploy or auto-update is still running; retry later |
| `No such file or directory: /sbin/shutdown` | Non-Debian/Ubuntu host; adjust the reboot task |
| Reboot needed but not scheduled | Confirm `os_update_reboot_enabled` is true and the run was not `check` |

## Security notes

- The controller key can run sudo on three hosts. Keep it dedicated, without a
  passphrase only if the M2 is appropriately protected, and restrict it in
  `authorized_keys` if you prefer.
- `host_key_checking` is enabled. Do not disable it to work around an unknown
  fingerprint.
- Ansible and the collection are installed in a user-owned venv, not
  system-wide.
- OS updates take the same lock as release deploys, so a release cannot move
  the checkout while updates are running.
