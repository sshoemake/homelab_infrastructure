#!/usr/bin/env bash
#
# Render per-service env/config files from the canonical config/homelab.env.
#
# Usage:
#   ./scripts/render-homelab-env.sh [--config path] [--dry-run]
#
# Behavior:
# - Reads canonical KEY=VALUE config (dotenv-style, simple parser).
# - For mapped services, creates target file from .env.example when missing.
# - Updates only keys that are explicitly set (non-empty) in canonical config.
# - Never prints secret values.
#
# This keeps existing per-service file locations/formats for compatibility.

set -Eeuo pipefail
IFS=$'\n\t'

readonly SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
readonly REPO_ROOT="$(cd -- "${SCRIPT_DIR}/.." && pwd)"

CONFIG_PATH="${REPO_ROOT}/config/homelab.env"
DRY_RUN=0
ONLY_SERVICES=""

log() { printf '[render-env] %s\n' "$*"; }
die() { printf '[render-env] ERROR: %s\n' "$*" >&2; exit 1; }

usage() {
  cat <<'USAGE'
Usage:
  ./scripts/render-homelab-env.sh [--config path] [--dry-run]

Options:
  --config PATH  Canonical config file (default: config/homelab.env)
  --only LIST    Comma-separated service keys to render (portainer,homeassistant,cloudflare,traefik,meal,backups,notifications)
  --dry-run      Show what would change without writing files
  --help         Show help
USAGE
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --config)
      [[ $# -ge 2 ]] || die "--config requires a value"
      CONFIG_PATH="$2"; shift 2 ;;
    --only)
      [[ $# -ge 2 ]] || die "--only requires a value"
      ONLY_SERVICES="$2"; shift 2 ;;
    --dry-run)
      DRY_RUN=1; shift ;;
    --help|-h)
      usage; exit 0 ;;
    *)
      die "Unknown option: $1" ;;
  esac
done

if [[ ! -f "${CONFIG_PATH}" ]]; then
  log "Canonical config not found (${CONFIG_PATH}); nothing to render."
  log "Copy config/homelab.env.example to config/homelab.env and fill values as needed."
  exit 0
fi

command -v python3 >/dev/null 2>&1 || die "python3 is required"

python3 - "$REPO_ROOT" "$CONFIG_PATH" "$DRY_RUN" "$ONLY_SERVICES" <<'PY'
import os, sys, shutil
from pathlib import Path

repo = Path(sys.argv[1])
config_path = Path(sys.argv[2])
dry_run = sys.argv[3] == '1'
only = {x.strip() for x in sys.argv[4].split(',') if x.strip()} if len(sys.argv) > 4 else set()

def parse_env(path: Path):
    data = {}
    for raw in path.read_text(encoding='utf-8').splitlines():
        line = raw.strip()
        if not line or line.startswith('#'):
            continue
        if line.startswith('export '):
            line = line[7:].strip()
        if '=' not in line:
            continue
        k, v = line.split('=', 1)
        k = k.strip()
        v = v.strip()
        if len(v) >= 2 and ((v[0] == v[-1] == '"') or (v[0] == v[-1] == "'")):
            v = v[1:-1]
        data[k] = v
    return data

cfg = parse_env(config_path)

# Convenience defaults/fallbacks.
if cfg.get('HOMELAB_TIMEZONE') and not cfg.get('TZ'):
    cfg['TZ'] = cfg['HOMELAB_TIMEZONE']
if not cfg.get('TRAEFIK_CF_API_TOKEN') and cfg.get('CLOUDFLARE_API_TOKEN'):
    cfg['TRAEFIK_CF_API_TOKEN'] = cfg['CLOUDFLARE_API_TOKEN']

def upsert_env_file(target: Path, example: Path | None, keys: list[str]):
    wanted = {k: cfg.get(k, '') for k in keys if cfg.get(k, '') != ''}
    if not wanted and not target.exists():
        return False, 'skipped (no values set)'

    if not target.exists():
        if example and example.exists():
            target.parent.mkdir(parents=True, exist_ok=True)
            if not dry_run:
                shutil.copy2(example, target)
            created = True
        else:
            target.parent.mkdir(parents=True, exist_ok=True)
            if not dry_run:
                target.write_text('', encoding='utf-8')
            created = True
    else:
        created = False

    if not wanted:
        return created, ('created from example' if created else 'unchanged')

    original = target.read_text(encoding='utf-8') if target.exists() and not (dry_run and created and example and example.exists()) else (example.read_text(encoding='utf-8') if (example and example.exists()) else '')
    if dry_run and created and example and example.exists():
        original = example.read_text(encoding='utf-8')
    elif dry_run and created and not (example and example.exists()):
        original = ''
    elif dry_run and not target.exists():
        original = ''

    lines = original.splitlines()
    seen = set()
    out = []
    for line in lines:
        if '=' in line and not line.lstrip().startswith('#'):
            k = line.split('=', 1)[0].strip()
            if k in wanted:
                out.append(f"{k}={wanted[k]}")
                seen.add(k)
                continue
        out.append(line)
    for k, v in wanted.items():
        if k not in seen:
            out.append(f"{k}={v}")
    new = '\n'.join(out) + ('\n' if out else '')

    old = original if original.endswith('\n') or original == '' else original + '\n'
    if new == old and not created:
        return False, 'unchanged'
    if not dry_run:
        target.write_text(new, encoding='utf-8')
    changed_keys = [k for k in wanted.keys() if f"{k}=" in new]
    action = 'created+updated' if created else 'updated'
    return True, f"{action} ({', '.join(changed_keys)})"

mappings = [
    ('portainer', repo/'portainer/compose/.env', repo/'portainer/compose/.env.example', ['PORTAINER_VERSION']),
    ('homeassistant', repo/'homeassistant/compose/.env', repo/'homeassistant/compose/.env.example', ['HA_IMAGE', 'TZ', 'HA_CONFIG_DIR']),
    ('cloudflare', repo/'cloudflare/.env', repo/'cloudflare/.env.example', ['CLOUDFLARE_API_TOKEN','CLOUDFLARE_ZONE_ID','CLOUDFLARE_RECORD_ID','CLOUDFLARE_RECORD_NAME']),
    ('traefik', repo/'traefik/.env', repo/'traefik/.env.example', ['TRAEFIK_VERSION','TRAEFIK_CF_API_TOKEN']),
    ('meal', repo/'meal_project/compose/.env.prod', repo/'meal_project/compose/.env.example', ['DJANGO_SETTINGS_MODULE','DJANGO_SECRET_KEY','DJANGO_DEBUG','DJANGO_ALLOWED_HOSTS','DJANGO_CSRF_TRUSTED_ORIGINS','POSTGRES_DB','POSTGRES_USER','POSTGRES_PASSWORD','POSTGRES_HOST','POSTGRES_VERSION']),
    ('backups', repo/'backups/remote/.env', repo/'backups/remote/.env.example', ['REMOTE_HOST','REMOTE_USER','REMOTE_BASE_DIR','SSH_KEY','SSH_PORT','LOCAL_BACKUP_DIR','AGE_RECIPIENT','LOCK_WAIT_SECONDS']),
]

changed_any = False
for name, target, example, keys in mappings:
    if only and name not in only:
        continue
    changed, msg = upsert_env_file(target, example, keys)
    rel = target.relative_to(repo)
    prefix = '[dry-run] ' if dry_run else ''
    print(f"[render-env] {prefix}{rel}: {msg}")
    changed_any = changed_any or changed

# Notifications/msmtp is a special non-dotenv format; only render when meaningful values are present.
# Ignore host/port/provider defaults so copying the example doesn't create a real msmtp config accidentally.
smtp_keys = ['SMTP_FROM','SMTP_USER','SMTP_APP_PASSWORD','NOTIFY_TO','SMTP_LOGFILE','MSMTP_ACCOUNT']
smtp_requested = (not only) or ('notifications' in only)
if smtp_requested and any(cfg.get(k,'') for k in smtp_keys):
    msmtp_dir = Path.home()/'.config/msmtp'
    msmtp_cfg = msmtp_dir/'config'
    host = cfg.get('SMTP_HOST','smtp.gmail.com')
    port = cfg.get('SMTP_PORT','587')
    from_addr = cfg.get('SMTP_FROM','')
    user = cfg.get('SMTP_USER', from_addr)
    password = cfg.get('SMTP_APP_PASSWORD','')
    account = cfg.get('MSMTP_ACCOUNT', cfg.get('SMTP_PROVIDER','gmail'))
    logfile = cfg.get('SMTP_LOGFILE', str(Path.home()/'.config/msmtp/msmtp.log'))
    if not dry_run:
        msmtp_dir.mkdir(parents=True, exist_ok=True)
    content = f"""# Gmail SMTP configuration
# Managed from config/homelab.env by scripts/render-homelab-env.sh

defaults
auth           on
tls            on
tls_starttls   on
tls_trust_file /etc/ssl/certs/ca-certificates.crt
logfile        {logfile}

account        {account}
host           {host}
port           {port}
from           {from_addr}
user           {user}
password       {password}

account default : {account}
"""
    if msmtp_cfg.exists():
        # don't overwrite an existing real config unless it looks like our managed block? be safe: only if missing
        print(f"[render-env] {'[dry-run] ' if dry_run else ''}{msmtp_cfg}: exists, not overwritten (manage manually)")
    else:
        if not dry_run:
            msmtp_cfg.write_text(content, encoding='utf-8')
            os.chmod(msmtp_cfg, 0o600)
            os.chmod(msmtp_dir, 0o700)
        print(f"[render-env] {'[dry-run] ' if dry_run else ''}{msmtp_cfg}: created")
elif smtp_requested:
    print('[render-env] notifications/msmtp config: skipped (no SMTP values set)')

if not changed_any:
    pass
PY
