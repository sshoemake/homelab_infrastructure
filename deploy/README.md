# Release Deploys

`deploy/` turns a GitHub release tag into a validated deployment on the Odroid
M2. It is intentionally separate from the daily automatic image updates in
[`../auto-update/`](../auto-update/README.md):

- **Auto-update** follows upstream image tags for Portainer, Traefik, and Home
  Assistant once a day, bounded by change-level policy.
- **Release deploys** follow tags that you publish for your own applications.
  The poller checks once a minute, so a release can be live and validated within
  a few minutes without exposing an inbound webhook or running a GitHub runner.

## What it does

```text
cron every minute
      |
      v
deploy/poll.sh
      |
      +-- read the deployed Meal_Project tag from ~/backups/meal_project/deploy.state
      +-- list remote release tags with `git ls-remote` (no GitHub token)
      +-- if a strictly newer vX.Y.Z tag exists, run:
      |       meal_project/compose/deploy.sh <tag> --yes
      +-- verify https://sshoemake.com/api/v1/version/ reports <tag>
      +-- email success or failure
      +-- record the result and block a failed tag from retrying
```

The existing Meal_Project helper performs the actual safety work:

- verifies the GitHub release image digest,
- creates and validates a PostgreSQL backup,
- runs Django migrations,
- recreates only the `web` container,
- checks the public HTTPS `/health`, `/`, and version endpoints,
- rolls back on failure where possible.

The poller adds release discovery, retry-loop protection, and notifications.

## Tag rules

Only tags that match the configured pattern are considered:

| Service | Tag format | Example |
|---|---|---|
| Meal_Project | `vMAJOR.MINOR.PATCH` | `v2.4.5` |
| Infrastructure (planned) | `MAJOR.MINOR.PATCH` | `1.2.3` |

Infrastructure releases deliberately do **not** use a `v` prefix. The converge
path for infrastructure tags is added in a later change; `infra_enabled` stays
`0` until then.

The poller never deploys a branch push, a draft, a prerelease, a non-semver tag,
or a version older than the recorded deployment.

## Safety behavior

- **One poll at a time.** A non-blocking `flock` prevents overlapping deploys.
- **No overlap with other host changes.** The poller waits while an automatic
  update, a Meal_Project backup, or a manual Meal_Project deploy is running.
  The daily automatic update takes the shared side of the same lock and skips
  its run if a release deploy is already applying changes.
- **No token or inbound port.** `git ls-remote` over HTTPS is enough.
- **Clean handoff.** A failed deploy is recorded as `blocked_tag` and skipped on
  later polls. Fix the release, then clear the block manually.
- **Pause switch.** Create `~/.local/state/homelab/deploy.pause` to stop all
  automatic deploys without editing the crontab.
- **Email only on real attempts.** No-ops do not send mail. Repeated network
  errors are logged once per distinct message, not every minute.
- **Version assertion.** A successful container restart is not enough; the
  public `/api/v1/version/` endpoint must report the exact deployed tag.

## Configuration

Edit [`deploy.conf`](deploy.conf). The important keys:

| Key | Default | Purpose |
|---|---|---|
| `enabled` | `1` | Master switch for the poller |
| `notify` | `1` | Send success/failure email |
| `deploy_timeout_minutes` | `30` | Kill a hung deploy attempt |
| `meal_enabled` | `1` | Enable Meal_Project release deploys |
| `meal_repo_url` | `https://github.com/sshoemake/Meal_Project.git` | Remote tags to watch |
| `meal_tag_pattern` | `^v[0-9]+\.[0-9]+\.[0-9]+$` | Accepted release tags |
| `meal_version_url` | `https://sshoemake.com/api/v1/version/` | Post-deploy assertion |
| `infra_enabled` | `0` | Reserved for the infrastructure converge path |

The deployed tag is read from `~/backups/meal_project/deploy.state`, which the
deploy helper already writes. If that file is missing, the poller refuses to
guess and skips automatic deploys. Deploy once manually first.

## Commands

Run from the repository root on any checkout:

```bash
./deploy/poll.sh --check          # config/path validation, no network or Docker
./deploy/poll.sh --plan           # show deployed vs latest release
./deploy/poll.sh --status         # show recorded state
./deploy/poll.sh --apply          # run one deploy cycle now
./deploy/poll.sh --pause          # stop automatic deploys
./deploy/poll.sh --resume         # resume automatic deploys
./deploy/poll.sh --clear-block meal   # retry after fixing a failed release
```

`--check` is also run by [`../scripts/check.sh`](../scripts/check.sh) and CI.

## Install on the M2

The poller is installed by the tracked crontab:

```bash
cd ~/homelab_infrastructure
git pull
crontab cron/odroidm2.crontab
crontab -l | grep deploy/poll.sh
```

Then validate before trusting it:

```bash
./deploy/poll.sh --check
./deploy/poll.sh --plan
tail -n 50 ~/.local/state/homelab/deploy_cron.log
```

`--plan` reads the remote tag list but does not change anything.

## Logs and state

```text
~/.local/state/homelab/deploy.log        # poller decisions and errors
~/.local/state/homelab/deploy_cron.log   # cron wrapper output and deploy script output
~/.local/state/homelab/deploy_state.json # blocked tag and last result (mode 0600)
~/.local/state/homelab/deploy.pause      # optional pause marker
~/.local/state/homelab/deploy.lock       # exclusive lock held during a deploy
~/backups/meal_project/deploy.state      # deployed/rollback tags (owned by deploy.sh)
~/backups/meal_project/operation.lock    # held during a deploy or backup
~/backups/meal_project/*.dump            # pre-deploy PostgreSQL backups
```

## Troubleshooting

**Nothing happens after a release.** Check that the tag matches the pattern and
that the deploy state file exists:

```bash
git ls-remote --tags --refs https://github.com/sshoemake/Meal_Project.git
cat ~/backups/meal_project/deploy.state
./deploy/poll.sh --plan
```

**A release failed and is blocked.** Inspect `deploy.log` and the deploy output
in `deploy_cron.log`, fix the release, then clear the block:

```bash
./deploy/poll.sh --status
./deploy/poll.sh --clear-block meal
```

**Roll back manually.**

```bash
./meal_project/compose/deploy.sh --rollback
```

**Stop all automatic deploys.**

```bash
touch ~/.local/state/homelab/deploy.pause
```
