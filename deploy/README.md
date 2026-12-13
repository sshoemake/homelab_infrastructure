# Release Deploys

`deploy/` turns a GitHub release tag into a validated deployment on the Odroid
M2. It is intentionally separate from the daily automatic image updates in
[`../auto-update/`](../auto-update/README.md):

- **Auto-update** follows upstream image tags for Portainer, Traefik, and Home
  Assistant once a day, bounded by change-level policy.
- **Release deploys** follow tags that you publish for your own applications and
  for this infrastructure repository. The poller checks every two minutes, so a
  release can be live and validated within a few minutes without exposing an
  inbound webhook or running a GitHub runner.

## What deploys when

| Event | Result |
|---|---|
| Meal_Project publishes a `vX.Y.Z` release | The poller deploys it automatically |
| You run the infrastructure **Release** workflow | It tags and publishes `X.Y.Z`; the poller converges the host automatically |
| You merge infrastructure changes to `main` | **Nothing deploys** |
| Daily upstream image updates | The existing `daily_cycle.sh` handles them separately |

Infrastructure auto-deploy is release-gated, not merge-gated. That gives you an
immutable target, a clear rollback point, and a place to attach release notes.

## Architecture

```text
cron every 2 minutes
      |
      v
~/.local/bin/homelab-deploy-poll
      |
      +-- try the poller in ~/homelab_infrastructure
      +-- fall back to ~/.local/share/homelab/deploy if it is broken
      |
      v
deploy/poll.sh  (one exclusive deploy.lock)
      |
      +-- Infrastructure: list remote tags with `git ls-remote`
      |     +-- if a strictly newer X.Y.Z tag exists:
      |           deploy/converge.sh <tag> --yes
      |
      +-- Meal_Project: list remote tags with `git ls-remote` (no token)
            +-- if a strictly newer vX.Y.Z tag exists:
                  meal_project/compose/deploy.sh <tag> --yes
            +-- verify https://sshoemake.com/api/v1/version/
```

The infrastructure converge is applied first in each cycle. If it fails, the
Meal_Project deploy waits for the next cycle instead of deploying onto a host
that just rolled back.

The existing helpers perform the actual safety work:

- **Meal_Project**: verifies the GitHub release image digest, creates and
  validates a PostgreSQL backup, runs Django migrations, recreates only the
  `web` container, checks the public HTTPS `/health`, `/`, and version
  endpoints, and rolls back where possible.
- **Portainer, Traefik, Home Assistant**: each reconcile path validates Compose,
  takes its existing backup, recreates only its own container, and verifies the
  container, version, and route.

The poller adds release discovery, serialization, retry-loop protection, and
notifications.

## Tag rules

Only tags that match the configured pattern are considered:

| Service | Tag format | Example |
|---|---|---|
| Meal_Project | `vMAJOR.MINOR.PATCH` | `v2.4.5` |
| Infrastructure | `MAJOR.MINOR.PATCH` | `1.2.3` |

Infrastructure releases deliberately do **not** use a `v` prefix. The poller
never deploys a branch push, a draft, a prerelease, a non-semver tag, or a
version older than the recorded deployment.

### Tag protection is a security boundary

The M2 has passwordless sudo, and a tag can execute code as `odroid`. Before
enabling unattended infrastructure deploys:

- Protect `main` on both repositories.
- Restrict who can create `v*` tags in Meal_Project and `X.Y.Z` tags here.
- Protect `.github/workflows/release.yml` so a pull request cannot rewrite the
  release process.

Without those controls, anyone who can push a tag can run code on the M2.

If you protect tags with a ruleset, confirm the Release workflow can still
create them. The workflow uses `github.token` by default. If the ruleset blocks
that token, add a `RELEASE_TOKEN` repository secret containing a fine-grained
personal access token with `contents: write` and grant it a ruleset bypass. The
workflow uses `RELEASE_TOKEN` when present and falls back to `github.token`
otherwise.

## Infrastructure releases

Run **Actions → Release → Run workflow** and choose `patch`, `minor`, or
`major`. The workflow:

1. checks out `main` with tags,
2. runs `./scripts/check.sh` and creates isolated host `.env` files like CI
   does,
3. runs `./scripts/sanity-check.sh --host`,
4. computes the next `MAJOR.MINOR.PATCH` tag,
5. creates and pushes an annotated tag,
6. publishes a GitHub Release with generated notes.

The workflow never deploys. The M2 poller does that after it sees the tag.

### Converge behavior

`deploy/converge.sh <tag>`:

1. requires a clean tracked working tree (untracked runtime files are allowed),
2. fetches tags and `origin/main`,
3. verifies the tag commit is reachable from `origin/main`,
4. records the previous tag and commit,
5. checks out the tag in detached-HEAD mode,
6. runs `./scripts/sanity-check.sh --host`,
7. applies only the stacks whose files changed:

   ```text
   Portainer -> Meal_Project -> Home Assistant -> Traefik
   ```

8. runs `./updates/health.sh`,
9. installs the stable wrapper when needed, refreshes the last-known-good
   poller copy, and installs the tracked crontab,
10. records `DEPLOYED_TAG`, `DEPLOYED_COMMIT`, `PREVIOUS_TAG`, and the result.

Traefik is last because it is the shared ingress. The cron wrapper is installed
after the health check so a release cannot replace the poller with a known-bad
copy before it has proven itself. The installed wrapper is kept across
converges unless `deploy/install.sh --force` is used, which keeps the entry
point stable even if a release ships a broken wrapper.

A change that only touches documentation still updates the recorded release
but applies no stacks.

### Failure and rollback

If any step fails after the checkout moves:

1. the previous commit is restored,
2. changed stacks are re-applied in reverse order,
3. the host health check runs again,
4. the failed tag is recorded in `FAILED_TAG`,
5. the tag is blocked from automatic retries,
6. a failure email is sent.

If rollback cannot be verified, the state records `LAST_RESULT=rollback-failed`
and creates `~/.local/state/homelab/deploy.pause`. Automatic deploys stop until
you recover the host manually and remove the pause marker.

A failed infrastructure deploy skips the Meal_Project deploy for that cycle.

### Manual rollback

```bash
./deploy/converge.sh --rollback --yes
```

This returns to `PREVIOUS_TAG`/`PREVIOUS_COMMIT` from the state file. It keeps
the failed tag blocked. After investigating, clear the block:

```bash
./deploy/poll.sh --clear-block infra
```

To return the production checkout to `main` while keeping the current
containers running:

```bash
git -C ~/homelab_infrastructure switch main
```

The next converge moves it back to detached HEAD at the release tag.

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
  errors are logged once per distinct message, not every poll.
- **Version assertion.** A successful Meal_Project container restart is not
  enough; the public `/api/v1/version/` endpoint must report the exact deployed
  tag.
- **Self-deploy fallback.** Cron calls a stable wrapper outside the repository.
  If a release breaks `deploy/poll.py` or it fails its own read-only preflight,
  the wrapper falls back to the last known-good copy from the previous
  successful converge.

## Configuration

Edit [`deploy.conf`](deploy.conf). The important keys:

| Key | Default | Purpose |
|---|---|---|
| `enabled` | `1` | Master switch for the poller |
| `notify` | `1` | Send success/failure email |
| `deploy_timeout_minutes` | `30` | Kill a hung deploy attempt |
| `meal_enabled` | `1` | Enable Meal_Project release deploys |
| `meal_repo_url` | `https://github.com/sshoemake/Meal_Project.git` | Remote tags to watch |
| `meal_tag_pattern` | `^v[0-9]+\.[0-9]+\.[0-9]+$` | Accepted Meal_Project tags |
| `meal_version_url` | `https://sshoemake.com/api/v1/version/` | Post-deploy assertion |
| `infra_enabled` | `1` | Enable infrastructure release converges |
| `infra_repo_url` | `https://github.com/sshoemake/homelab_infrastructure.git` | Remote tags to watch |
| `infra_tag_pattern` | `^[0-9]+\.[0-9]+\.[0-9]+$` | Accepted infrastructure tags |

The deployed Meal_Project tag is read from
`~/backups/meal_project/deploy.state`, which the deploy helper already writes.
If that file is missing, the poller refuses to guess and skips automatic
deploys. Deploy once manually first.

The infrastructure deployed tag is read from
`~/.local/state/homelab/infra_deploy.state`. Run `./deploy/converge.sh <tag>`
once manually to create it. Until then, the poller reports the missing state and
does not converge.

## Commands

Run from the repository root on any checkout:

```bash
./deploy/poll.sh --check             # config/path validation, no network or Docker
./deploy/poll.sh --plan              # show deployed vs latest release for both
./deploy/poll.sh --status            # show recorded state
./deploy/poll.sh --apply             # run one deploy cycle now
./deploy/poll.sh --pause             # stop automatic deploys
./deploy/poll.sh --resume            # resume automatic deploys
./deploy/poll.sh --clear-block meal  # retry after fixing a failed release
./deploy/poll.sh --clear-block infra

./deploy/converge.sh --check         # converge path validation, no Docker
./deploy/converge.sh --plan          # show target and changed stacks
./deploy/converge.sh 1.2.3 --yes     # apply a release manually
./deploy/converge.sh --rollback --yes

./deploy/install.sh --crontab        # install the wrapper, LKG copy, and crontab
./deploy/install.sh --force          # replace an existing wrapper after reviewing it
```

`--check` is also run by [`../scripts/check.sh`](../scripts/check.sh) and CI.

## First-time install on the M2

The poller is installed by the tracked crontab, but cron now points at a stable
wrapper outside the repository. Install it once:

```bash
cd ~/homelab_infrastructure
git pull --ff-only
./deploy/install.sh --crontab
crontab -l | grep homelab-deploy-poll
```

Then validate before trusting it:

```bash
./deploy/poll.sh --check
./deploy/poll.sh --plan
tail -n 50 ~/.local/state/homelab/deploy_cron.log
```

Do one supervised infrastructure converge to establish the state file:

```bash
./deploy/converge.sh --check
./deploy/converge.sh <tag> --yes --force
./deploy/poll.sh --plan
```

Use `--force` for the first converge so every stack is reconciled and
health-checked, not just recorded. After that, publishing a tag is enough.

## Logs and state

```text
~/.local/state/homelab/deploy.log           # poller and converge decisions
~/.local/state/homelab/deploy_cron.log      # cron wrapper output and deploy output
~/.local/state/homelab/deploy_state.json    # blocked tags and last results (mode 0600)
~/.local/state/homelab/infra_deploy.state   # deployed/previous/ failed infrastructure tags
~/.local/state/homelab/deploy.pause         # optional pause marker
~/.local/state/homelab/deploy.lock          # exclusive lock held during a deploy
~/.local/bin/homelab-deploy-poll            # stable cron entry point
~/.local/share/homelab/deploy/              # last-known-good poller
~/backups/meal_project/deploy.state         # deployed/rollback Meal tags (owned by deploy.sh)
~/backups/meal_project/operation.lock       # held during a Meal deploy or backup
~/backups/meal_project/*.dump               # pre-deploy PostgreSQL backups
~/backups/portainer/                        # Portainer deploy backups
~/backups/traefik/                          # Traefik configuration backups
~/backups/homeassistant/                    # Home Assistant upgrade/reconcile backups
```

## Troubleshooting

**Nothing happens after a release.** Check that the tag matches the pattern and
that the deployed state exists:

```bash
git ls-remote --tags --refs https://github.com/sshoemake/Meal_Project.git
git ls-remote --tags --refs https://github.com/sshoemake/homelab_infrastructure.git
cat ~/backups/meal_project/deploy.state
cat ~/.local/state/homelab/infra_deploy.state
./deploy/poll.sh --plan
```

**A release failed and is blocked.** Inspect `deploy.log` and the deploy output
in `deploy_cron.log`, fix the release, then clear the block:

```bash
./deploy/poll.sh --status
./deploy/poll.sh --clear-block meal
./deploy/poll.sh --clear-block infra
```

**Roll back manually.**

```bash
./meal_project/compose/deploy.sh --rollback
./deploy/converge.sh --rollback --yes
```

**Automatic deploys are paused.** Find out why:

```bash
cat ~/.local/state/homelab/infra_deploy.state
cat ~/.local/state/homelab/deploy.log
```

Recover the host, then remove `~/.local/state/homelab/deploy.pause`.

**Stop all automatic deploys.**

```bash
touch ~/.local/state/homelab/deploy.pause
```

**The repository poller is broken.** The wrapper automatically uses the last
known-good copy. Repair the checkout, then run:

```bash
./deploy/install.sh
```
