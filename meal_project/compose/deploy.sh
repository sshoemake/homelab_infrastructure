#!/usr/bin/env bash
#
# Deploy a versioned Meal_Project release to the Odroid host.
#
# Run from the infrastructure repository root:
#   ./meal_project/compose/deploy.sh v2.4.0 [--yes]
#
# Roll back to the previously deployed release recorded in state:
#   ./meal_project/compose/deploy.sh --rollback [--yes]
#
# Opt-in pre-deploy smoke test against a throwaway database on loopback:
#   ./meal_project/compose/deploy.sh --smoke v2.4.0
#
# Apply a PostgreSQL minor image upgrade, optionally updating the pinned
# POSTGRES_VERSION in .env.prod (backs up first and rolls back on failure):
#   ./meal_project/compose/deploy.sh --db-upgrade [X.Y] [--yes]
#
# Upgrade the separately managed Traefik stack, optionally updating the pinned
# TRAEFIK_VERSION in traefik/.env (backs up first and rolls back on failure):
#   ./meal_project/compose/deploy.sh --traefik [vX.Y.Z] [--yes]
#
# Validate repository paths and required files without Docker or a TTY:
#   ./meal_project/compose/deploy.sh --check [--host]
#
# Show all options:
#   ./meal_project/compose/deploy.sh --help
#
# Optional public HTTPS check base URL ("/health", "/", and the version
# endpoint are checked):
#   MEAL_PROJECT_HEALTHCHECK_URL="https://sshoemake.com" \
#     ./meal_project/compose/deploy.sh v2.4.0
#
# Optional backup/state location:
#   MEAL_PROJECT_BACKUP_DIR="$HOME/backups/meal_project" \
#     ./meal_project/compose/deploy.sh v2.4.0
#
# Emergency-only digest verification bypass:
#   MEAL_PROJECT_SKIP_DIGEST_VERIFY=1 ./meal_project/compose/deploy.sh v2.4.0
#
# Emergency-only public version assertion bypass:
#   MEAL_PROJECT_SKIP_VERSION_CHECK=1 ./meal_project/compose/deploy.sh v2.4.0
#
set -Eeuo pipefail
IFS=$'\n\t'

readonly SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
readonly PROJECT_DIR="$(cd -- "${SCRIPT_DIR}/.." && pwd)"
readonly REPO_ROOT="$(cd -- "${PROJECT_DIR}/.." && pwd)"
readonly COMPOSE_BASE="${PROJECT_DIR}/compose/docker-compose.yml"
readonly COMPOSE_PROD="${PROJECT_DIR}/compose/docker-compose.prod.yml"
readonly ENV_FILE="${PROJECT_DIR}/compose/.env.prod"
readonly IMAGE_REPOSITORY="ghcr.io/sshoemake/meal_project"
readonly GITHUB_REPO="sshoemake/Meal_Project"
readonly BACKUP_DIR="${MEAL_PROJECT_BACKUP_DIR:-${HOME}/backups/meal_project}"
readonly HEALTHCHECK_URL="${MEAL_PROJECT_HEALTHCHECK_URL:-https://sshoemake.com/}"
readonly STATE_FILE="${BACKUP_DIR}/deploy.state"
readonly SKIP_DIGEST_VERIFY="${MEAL_PROJECT_SKIP_DIGEST_VERIFY:-0}"
readonly SKIP_VERSION_CHECK="${MEAL_PROJECT_SKIP_VERSION_CHECK:-0}"
readonly SMOKE_COMPOSE_FILE="${PROJECT_DIR}/compose/docker-compose.smoke.yml"
readonly SMOKE_PROJECT_NAME="meal-project-smoke"

# Traefik is an independent Compose project that shares only traefik_public.
readonly TRAEFIK_DIR="${REPO_ROOT}/traefik"
readonly TRAEFIK_COMPOSE_FILE="${TRAEFIK_DIR}/docker-compose.yml"
readonly TRAEFIK_ENV_FILE="${TRAEFIK_DIR}/.env"
readonly TRAEFIK_BACKUP_DIR="${TRAEFIK_BACKUP_DIR:-${HOME}/backups/traefik}"
readonly TRAEFIK_BACKUP_KEEP="${TRAEFIK_BACKUP_KEEP:-5}"

# Logs go to stderr so stdout capture (for example, PULLED_DIGEST) stays clean.
log()  { printf '[%s] %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*" >&2; }
die()  { log "ERROR: $*"; exit 1; }
warn() { log "WARNING: $*"; }

ASSUME_YES=0

confirm() {
    local prompt="$1" answer

    # Non-interactive runs (cron, pipelines) and --yes always proceed.
    [[ "${ASSUME_YES}" == "1" ]] && return 0
    [[ -t 0 ]] || return 0

    read -r -p "${prompt} [y/N] " answer
    [[ "${answer}" =~ ^[Yy]([Ee][Ss])?$ ]]
}

CHECK_FAILURES=0

check_ok()   { printf '  ok   %s\n' "$*"; }
check_skip() { printf '  skip %s\n' "$*"; }
check_fail() {
    printf '  FAIL %s\n' "$*" >&2
    CHECK_FAILURES=$((CHECK_FAILURES + 1))
}

check_repo_path() {
    local label="$1" path="$2" kind="$3"

    case "${path}" in
        "${REPO_ROOT}"/*) ;;
        *) check_fail "${label} is outside the repository: ${path}"; return 0 ;;
    esac

    if [[ "${kind}" == "dir" && -d "${path}" ]]; then
        check_ok "${label}: ${path}"
    elif [[ "${kind}" == "file" && -f "${path}" ]]; then
        check_ok "${label}: ${path}"
    else
        check_fail "${label} not found: ${path}"
    fi
}

check_repo_file() { check_repo_path "$1" "$2" file; }
check_repo_dir()  { check_repo_path "$1" "$2" dir; }

# Validate repository assets without Docker, a TTY, or host-only files.
# --host additionally requires the local .env files that only exist on the M2.
preflight_check() {
    local host_mode="${1:-0}"

    CHECK_FAILURES=0
    log "Meal_Project preflight check"
    log "Repository: ${REPO_ROOT}"

    check_repo_file "Compose base" "${COMPOSE_BASE}"
    check_repo_file "Compose production overlay" "${COMPOSE_PROD}"
    check_repo_file "Compose smoke override" "${SMOKE_COMPOSE_FILE}"
    check_repo_file "Environment example" "${PROJECT_DIR}/compose/.env.example"

    check_repo_dir "Traefik directory" "${TRAEFIK_DIR}"
    check_repo_file "Traefik compose file" "${TRAEFIK_COMPOSE_FILE}"
    check_repo_file "Traefik static configuration" "${TRAEFIK_DIR}/traefik.yml"
    check_repo_dir "Traefik dynamic configuration" "${TRAEFIK_DIR}/dynamic"
    check_repo_file "Traefik environment example" "${TRAEFIK_DIR}/.env.example"

    if [[ "${host_mode}" == "1" ]]; then
        check_repo_file "Production environment file" "${ENV_FILE}"
        check_repo_file "Traefik environment file" "${TRAEFIK_ENV_FILE}"
    else
        if [[ -f "${ENV_FILE}" ]]; then
            check_ok "Production environment file: ${ENV_FILE}"
        else
            check_skip "Production environment file is host-only: ${ENV_FILE}"
        fi
        if [[ -f "${TRAEFIK_ENV_FILE}" ]]; then
            check_ok "Traefik environment file: ${TRAEFIK_ENV_FILE}"
        else
            check_skip "Traefik environment file is host-only: ${TRAEFIK_ENV_FILE}"
        fi
    fi

    if [[ "${CHECK_FAILURES}" -gt 0 ]]; then
        printf 'Preflight failed: %s problem(s).\n' "${CHECK_FAILURES}" >&2
        return 1
    fi

    log "Preflight OK."
    return 0
}

usage() {
    cat <<'EOF'
Usage:
  ./meal_project/compose/deploy.sh <release-tag> [--yes]
  ./meal_project/compose/deploy.sh --rollback [--yes]
  ./meal_project/compose/deploy.sh --smoke <release-tag>
  ./meal_project/compose/deploy.sh --db-upgrade [X.Y] [--yes]
  ./meal_project/compose/deploy.sh --traefik [vX.Y.Z] [--yes]
  ./meal_project/compose/deploy.sh --traefik --reconcile [--yes]
  ./meal_project/compose/deploy.sh --check [--host]
  ./meal_project/compose/deploy.sh --help

Flags:
  --yes    Skip the confirmation prompt (for scripts and cron). Without a TTY,
           confirmation is also skipped automatically.
  --check  Validate repository paths and required files, then exit. It does not
           need Docker, flock, or a TTY.
  --host   With --check, also require the host-only .env files.
  --reconcile
           With --traefik, recreate Traefik from the current Compose and static
           configuration even when the pinned version is unchanged. Used by
           deploy/converge.sh after an infrastructure release changes traefik/.

Examples:
  ./meal_project/compose/deploy.sh v2.4.0
  ./meal_project/compose/deploy.sh --rollback
  ./meal_project/compose/deploy.sh --smoke v2.4.0
  ./meal_project/compose/deploy.sh --db-upgrade 18.7
  ./meal_project/compose/deploy.sh --traefik v3.8.0
  ./meal_project/compose/deploy.sh --traefik v3.8.0 --yes
  ./meal_project/compose/deploy.sh --traefik --reconcile --yes

The --smoke mode runs the release image with production settings against a
throwaway PostgreSQL instance on loopback only. It does not touch production
and tears itself down when finished.

The --db-upgrade mode recreates only the PostgreSQL service. Pass the target
X.Y version (for example 18.7) to update POSTGRES_VERSION in .env.prod as part
of the upgrade, or omit it to use the version already pinned there. It takes
and validates a backup first, refuses major-version changes, and leaves the web
service running. It does not deploy an application release.

The --traefik mode upgrades the separately managed Traefik stack. Pass the
target vX.Y.Z version to update TRAEFIK_VERSION in traefik/.env as part of the
upgrade, or omit it to use the version already pinned there. It backs up the
Traefik configuration and certificate storage, pulls the target image,
recreates only the Traefik container, and verifies the running version. A
failed upgrade automatically restores the previous version. It retains the five
most recent backups under ~/backups/traefik and does not deploy an application
release.

Optional environment variables:
  MEAL_PROJECT_BACKUP_DIR        Backup/state directory (default: ~/backups/meal_project)
  MEAL_PROJECT_HEALTHCHECK_URL   Public HTTPS base URL to check after deployment
  MEAL_PROJECT_SKIP_DIGEST_VERIFY  Set to 1 to bypass image digest verification (emergency only)
  MEAL_PROJECT_SKIP_VERSION_CHECK  Set to 1 to bypass the public version assertion (emergency only)
  MEAL_PROJECT_SMOKE_PORT        Loopback port for --smoke (default: 8001)
  TRAEFIK_BACKUP_DIR             Traefik upgrade backup location (default: ~/backups/traefik)
  TRAEFIK_BACKUP_KEEP            Number of Traefik upgrade backups to retain (default: 5)
EOF
}

require_release_tag() {
    local tag="$1"
    [[ "${tag}" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]] \
        || die "Invalid release tag: ${tag}. Expected vMAJOR.MINOR.PATCH (for example v2.4.0). Mutable tags like 'latest' are not allowed."
}

read_state_value() {
    local key="$1"
    [[ -f "${STATE_FILE}" ]] || return 1
    local value
    value="$(grep -E "^${key}=" "${STATE_FILE}" | tail -n 1 | cut -d= -f2- || true)"
    [[ -n "${value}" ]] || return 1
    printf '%s' "${value}"
}

write_state() {
    local current_tag="$1"
    local current_digest="$2"
    local rollback_tag="$3"
    local rollback_digest="$4"
    local backup_file="$5"
    local web_id="$6"
    local previous_tag="${7:-}"
    local previous_digest="${8:-}"
    local tmp_state

    tmp_state="$(mktemp "${BACKUP_DIR}/.deploy_state.XXXXXX")"
    chmod 600 "${tmp_state}"
    cat > "${tmp_state}" <<EOF
STATE_VERSION=2
CURRENT_TAG=${current_tag}
CURRENT_DIGEST=${current_digest}
ROLLBACK_TAG=${rollback_tag}
ROLLBACK_DIGEST=${rollback_digest}
PREVIOUS_TAG=${previous_tag}
PREVIOUS_DIGEST=${previous_digest}
BACKUP_FILE=${backup_file}
WEB_ID=${web_id}
DEPLOYED_AT=$(date -u '+%Y-%m-%dT%H:%M:%SZ')
EOF
    mv -- "${tmp_state}" "${STATE_FILE}"
    chmod 600 "${STATE_FILE}"
}

check_public_https() {
    local base_url="$1"
    local normalized_base health_url root_url

    [[ "${base_url}" == https://* ]] || die "MEAL_PROJECT_HEALTHCHECK_URL must use HTTPS."

    normalized_base="${base_url%/}"
    health_url="${normalized_base}/health"
    root_url="${normalized_base}/"

    log "Checking public HTTPS health endpoint: ${health_url}"
    curl --fail --silent --show-error --location \
        --retry 12 --retry-delay 5 --retry-connrefused \
        --max-time 15 "${health_url}" >/dev/null \
        || die "HTTPS /health check failed. Database backup: ${BACKUP_FILE}"

    log "Checking public HTTPS root endpoint: ${root_url}"
    curl --fail --silent --show-error --location \
        --retry 12 --retry-delay 5 --retry-connrefused \
        --max-time 15 "${root_url}" >/dev/null \
        || die "HTTPS root check failed. Database backup: ${BACKUP_FILE}"

    log "Public HTTPS checks passed."
}

check_public_version() {
    local base_url="$1"
    local expected="$2"
    local version_url response actual

    [[ "${base_url}" == https://* ]] || die "MEAL_PROJECT_HEALTHCHECK_URL must use HTTPS."

    version_url="${base_url%/}/api/v1/version/"

    log "Checking public version endpoint: ${version_url}"
    response="$(curl --fail --silent --show-error --location \
        --retry 12 --retry-delay 5 --retry-connrefused \
        --max-time 15 "${version_url}")" \
        || die "HTTPS /api/v1/version/ check failed. Database backup: ${BACKUP_FILE}"

    actual="$(python3 -c '
import json
import sys

try:
    print(json.load(sys.stdin).get("version", ""))
except (ValueError, AttributeError):
    sys.exit(1)
' <<< "${response}")" \
        || die "Could not parse the version response from ${version_url}."

    [[ "${actual}" == "${expected}" ]] \
        || die "Public version (${actual}) does not match deployed release (${expected}). Database backup: ${BACKUP_FILE}"

    log "Public version confirmed: ${actual}"
}

expected_digest_for_release() {
    local tag="$1"
    local api_url body digest

    api_url="https://api.github.com/repos/${GITHUB_REPO}/releases/tags/${tag}"
    body="$(curl --fail --silent --show-error --location --max-time 20 "${api_url}")" \
        || die "Could not fetch release metadata for ${tag} from GitHub. Set MEAL_PROJECT_SKIP_DIGEST_VERIFY=1 only for emergencies."

    digest="$(printf '%s' "${body}" | python3 -c 'import json, re, sys
body = json.load(sys.stdin).get("body") or ""
m = re.search(r"ghcr\.io/[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+@(sha256:[a-f0-9]{64})", body)
print(m.group(1) if m else "")')"

    [[ -n "${digest}" ]] || die "Release ${tag} does not contain an image digest. Cannot verify image integrity."
    printf '%s' "${digest}"
}

verify_pulled_digest() {
    local tag="$1"
    local image_ref="${IMAGE_REPOSITORY}:${tag}"
    local pulled_digest expected repo_digest

    pulled_digest="$(docker image inspect --format '{{index .RepoDigests 0}}' "${image_ref}" 2>/dev/null || true)"
    if [[ "${pulled_digest}" == *@sha256:* ]]; then
        pulled_digest="${pulled_digest##*@}"
    else
        pulled_digest="$(docker image inspect --format '{{.Id}}' "${image_ref}" 2>/dev/null || true)"
    fi
    [[ "${pulled_digest}" == sha256:* ]] || die "Could not determine pulled image digest for ${image_ref}."

    if [[ "${SKIP_DIGEST_VERIFY}" == "1" ]]; then
        warn "MEAL_PROJECT_SKIP_DIGEST_VERIFY=1 set; skipping digest verification for ${image_ref} (${pulled_digest})."
        printf '%s' "${pulled_digest}"
        return 0
    fi

    expected="$(expected_digest_for_release "${tag}")"
    if [[ "${pulled_digest}" != "${expected}" ]]; then
        repo_digest="$(docker image inspect --format '{{join .RepoDigests " "}}' "${image_ref}" 2>/dev/null || true)"
        die "Image digest mismatch for ${image_ref}. Expected ${expected}, got ${pulled_digest}. RepoDigests: ${repo_digest}"
    fi

    log "Image digest verified: ${pulled_digest}"
    printf '%s' "${pulled_digest}"
}

MODE="deploy"
RELEASE_TAG=""
ROLLBACK_SOURCE_TAG=""
ROLLBACK_TARGET_TAG=""
ROLLBACK_TARGET_DIGEST=""
STATE_ROLLBACK_TAG=""
STATE_ROLLBACK_DIGEST=""
PRE_DEPLOY_TAG=""
PRE_DEPLOY_DIGEST=""
BACKUP_FILE=""
NEW_WEB_ID=""
SHOW_WEB_LOGS_ON_ERROR=0
SMOKE_ACTIVE=0
SMOKE_CONTAINER=""
TEMP_SMOKE_DIR=""
SMOKE_COMPOSE=()

DB_TARGET_VERSION=""
TRAEFIK_TARGET_VERSION=""
RECONCILE=0
DB_PREVIOUS_PIN=""
DB_PIN_APPLIED=0

mode_flag=""
positional=()
CHECK_ONLY=0
CHECK_HOST=0

for arg in "$@"; do
    case "${arg}" in
        --help|-h)
            usage
            exit 0
            ;;
        --yes)
            ASSUME_YES=1
            ;;
        --check)
            CHECK_ONLY=1
            ;;
        --host)
            CHECK_HOST=1
            ;;
        --reconcile)
            RECONCILE=1
            ;;
        --rollback|--db-upgrade|--traefik|--smoke)
            [[ -z "${mode_flag}" ]] || { usage >&2; exit 2; }
            mode_flag="${arg}"
            ;;
        --*)
            die "Unknown option: ${arg}. Run --help for usage."
            ;;
        *)
            positional+=("${arg}")
            ;;
    esac
done

if [[ "${CHECK_HOST}" == "1" && "${CHECK_ONLY}" != "1" ]]; then
    die "--host is only valid with --check."
fi

if [[ "${CHECK_ONLY}" == "1" ]]; then
    [[ -z "${mode_flag}" ]] || { usage >&2; exit 2; }
    [[ ${#positional[@]} -eq 0 ]] || { usage >&2; exit 2; }
    preflight_check "${CHECK_HOST}"
    exit $?
fi

case "${mode_flag}" in
    --rollback)
        MODE="rollback"
        [[ ${#positional[@]} -eq 0 ]] || { usage >&2; exit 2; }
        ;;
    --db-upgrade)
        MODE="db-upgrade"
        [[ ${#positional[@]} -le 1 ]] || { usage >&2; exit 2; }
        DB_TARGET_VERSION="${positional[0]:-}"
        if [[ -n "${DB_TARGET_VERSION}" ]]; then
            [[ "${DB_TARGET_VERSION}" =~ ^[0-9]+\.[0-9]+$ ]] \
                || die "Invalid PostgreSQL version: ${DB_TARGET_VERSION}. Expected X.Y (for example 18.7)."
        fi
        ;;
    --traefik)
        MODE="traefik"
        [[ ${#positional[@]} -le 1 ]] || { usage >&2; exit 2; }
        TRAEFIK_TARGET_VERSION="${positional[0]:-}"
        if [[ -n "${TRAEFIK_TARGET_VERSION}" ]]; then
            [[ "${TRAEFIK_TARGET_VERSION}" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]] \
                || die "Invalid Traefik version: ${TRAEFIK_TARGET_VERSION}. Expected vMAJOR.MINOR.PATCH (for example v3.8.0)."
        fi
        ;;
    --smoke)
        MODE="smoke"
        [[ ${#positional[@]} -eq 1 ]] || { usage >&2; exit 2; }
        RELEASE_TAG="${positional[0]}"
        require_release_tag "${RELEASE_TAG}"
        ;;
    "")
        [[ ${#positional[@]} -eq 1 ]] || { usage >&2; exit 2; }
        RELEASE_TAG="${positional[0]}"
        require_release_tag "${RELEASE_TAG}"
        ;;
esac

if [[ "${RECONCILE}" == "1" && "${MODE}" != "traefik" ]]; then
    die "--reconcile is only supported with --traefik."
fi

for command in docker curl flock seq grep mktemp python3 awk find sort; do
    command -v "${command}" >/dev/null 2>&1 || die "Required command not found: ${command}"
done

docker compose version >/dev/null 2>&1 || die "Docker Compose v2 is required."

[[ -f "${COMPOSE_BASE}" ]] || die "Compose file not found: ${COMPOSE_BASE}"
[[ -f "${COMPOSE_PROD}" ]] || die "Production Compose file not found: ${COMPOSE_PROD}"
[[ -f "${ENV_FILE}" ]] || die "Environment file not found: ${ENV_FILE}"

if [[ "${MODE}" == "rollback" ]]; then
    ROLLBACK_SOURCE_TAG="$(read_state_value CURRENT_TAG || true)"
    [[ -n "${ROLLBACK_SOURCE_TAG}" ]] || die "No CURRENT_TAG found in ${STATE_FILE}; cannot roll back."

    ROLLBACK_TARGET_TAG="$(read_state_value ROLLBACK_TAG || true)"
    if [[ -z "${ROLLBACK_TARGET_TAG}" ]]; then
        # Compatibility with the original v2 state file.
        ROLLBACK_TARGET_TAG="$(read_state_value PREVIOUS_TAG || true)"
    fi
    if [[ -z "${ROLLBACK_TARGET_TAG}" ]]; then
        die "No rollback target is recorded in ${STATE_FILE}. Deploy a known-good tag explicitly: ./meal_project/compose/deploy.sh vX.Y.Z"
    fi

    ROLLBACK_TARGET_DIGEST="$(read_state_value ROLLBACK_DIGEST || true)"
    if [[ -z "${ROLLBACK_TARGET_DIGEST}" ]]; then
        ROLLBACK_TARGET_DIGEST="$(read_state_value PREVIOUS_DIGEST || true)"
    fi

    RELEASE_TAG="${ROLLBACK_TARGET_TAG}"
    require_release_tag "${RELEASE_TAG}"
    warn "Rollback requested: ${ROLLBACK_SOURCE_TAG} -> ${RELEASE_TAG}. This assumes database migrations are backward compatible (expand/contract). Destructive migrations cannot be automatically reversed."
fi

# These names must match the image interpolation used in your Compose file.
export MEAL_PROJECT_IMAGE="${IMAGE_REPOSITORY}"
export MEAL_PROJECT_VERSION="${RELEASE_TAG}"

readonly COMPOSE_PROJECT_NAME="compose"

COMPOSE=(
    docker compose
    --project-directory "${PROJECT_DIR}"
    --env-file "${ENV_FILE}"
    -p "${COMPOSE_PROJECT_NAME}"
    -f "${COMPOSE_BASE}"
    -f "${COMPOSE_PROD}"
)

running_web_tag() {
    local container="$1" image tag

    [[ -n "${container}" ]] || return 1
    image="$(docker inspect --format '{{.Config.Image}}' "${container}" 2>/dev/null || true)"
    [[ -n "${image}" ]] || return 1

    tag="${image#"${IMAGE_REPOSITORY}":}"
    [[ "${tag}" != "${image}" ]] || return 1
    [[ "${tag}" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]] || return 1

    printf '%s' "${tag}"
}

running_web_digest() {
    local container="$1" image_id repo_digest

    [[ -n "${container}" ]] || return 1
    image_id="$(docker inspect --format '{{.Image}}' "${container}" 2>/dev/null || true)"
    [[ -n "${image_id}" ]] || return 1

    repo_digest="$(docker image inspect --format '{{index .RepoDigests 0}}' "${image_id}" 2>/dev/null || true)"
    if [[ "${repo_digest}" == *@sha256:* ]]; then
        printf '%s' "${repo_digest##*@}"
        return 0
    fi

    [[ "${image_id}" == sha256:* ]] || return 1
    printf '%s' "${image_id}"
}

print_web_logs() {
    local lines="${1:-50}" container="${2:-}" line

    if [[ -z "${container}" ]]; then
        container="$("${COMPOSE[@]}" ps -q web 2>/dev/null || true)"
    fi
    if [[ -z "${container}" ]]; then
        log "No web container available for log dump."
        return 0
    fi

    log "Last ${lines} lines from web container ${container}:"
    docker logs --tail "${lines}" "${container}" 2>&1 | while IFS= read -r line; do
        printf '    %s\n' "${line}" >&2
    done || true
}

read_env_value() {
    local file="$1" key="$2"
    grep -E "^${key}=" "${file}" 2>/dev/null | tail -n 1 | cut -d= -f2- || true
}

set_env_value() {
    local file="$1" key="$2" value="$3" temp

    [[ -f "${file}" ]] || die "Environment file not found: ${file}"

    temp="$(mktemp "${file}.XXXXXX")" \
        || die "Could not create a temporary environment file for ${file}."
    chmod 600 "${temp}"

    if ! awk -v key="${key}" -v value="${value}" '
        BEGIN { updated = 0 }
        index($0, key "=") == 1 {
            if (!updated) print key "=" value
            updated = 1
            next
        }
        { print }
        END {
            if (!updated) print key "=" value
        }
    ' "${file}" > "${temp}"; then
        rm -f -- "${temp}"
        die "Could not prepare the updated environment file: ${file}"
    fi

    if ! mv -f -- "${temp}" "${file}"; then
        rm -f -- "${temp}"
        die "Could not install the updated environment file: ${file}"
    fi
}

smoke_teardown() {
    local show_logs="${1:-0}"

    [[ "${SMOKE_ACTIVE}" == "1" ]] || return 0
    SMOKE_ACTIVE=0

    if [[ "${show_logs}" == "1" && -n "${SMOKE_CONTAINER}" ]]; then
        log "Last 80 lines from the smoke web container:"
        docker logs --tail 80 "${SMOKE_CONTAINER}" 2>&1 \
            | while IFS= read -r line; do
                printf '    %s\n' "${line}" >&2
            done || true
    fi

    log "Tearing down the smoke environment"
    "${SMOKE_COMPOSE[@]}" down -v --remove-orphans >/dev/null 2>&1 || true
}

run_smoke() {
    local postgres_version smoke_port secret_key db_password pulled_digest
    local smoke_env host_base attempt healthy

    [[ -f "${SMOKE_COMPOSE_FILE}" ]] \
        || die "Smoke Compose file not found: ${SMOKE_COMPOSE_FILE}"
    [[ -f "${ENV_FILE}" ]] \
        || die "Production environment file not found: ${ENV_FILE}"

    smoke_port="${MEAL_PROJECT_SMOKE_PORT:-8001}"
    [[ "${smoke_port}" =~ ^[0-9]+$ ]] \
        || die "MEAL_PROJECT_SMOKE_PORT must be numeric."

    postgres_version="$(read_env_value "${ENV_FILE}" POSTGRES_VERSION)"
    [[ -n "${postgres_version}" ]] || postgres_version="18.7"

    TEMP_SMOKE_DIR="$(mktemp -d)"
    chmod 700 "${TEMP_SMOKE_DIR}"
    smoke_env="${TEMP_SMOKE_DIR}/smoke.env"

    secret_key="$(python3 -c 'import secrets; print(secrets.token_urlsafe(48))')"
    db_password="$(python3 -c 'import secrets; print(secrets.token_urlsafe(24))')"

    cat > "${smoke_env}" <<EOF
MEAL_PROJECT_IMAGE=${IMAGE_REPOSITORY}
MEAL_PROJECT_VERSION=${RELEASE_TAG}
POSTGRES_VERSION=${postgres_version}
SMOKE_DJANGO_SECRET_KEY=${secret_key}
SMOKE_POSTGRES_DB=smoke_db
SMOKE_POSTGRES_USER=smoke_user
SMOKE_POSTGRES_PASSWORD=${db_password}
SMOKE_PORT=${smoke_port}
EOF
    chmod 600 "${smoke_env}"

    SMOKE_COMPOSE=(
        docker compose
        --project-directory "${PROJECT_DIR}"
        --env-file "${smoke_env}"
        -p "${SMOKE_PROJECT_NAME}"
        -f "${SMOKE_COMPOSE_FILE}"
    )

    SMOKE_ACTIVE=1

    log "Starting pre-deploy smoke test: ${IMAGE_REPOSITORY}:${RELEASE_TAG}"
    log "Smoke project: ${SMOKE_PROJECT_NAME} (isolated from production)"

    "${SMOKE_COMPOSE[@]}" config --quiet \
        || die "Smoke Compose configuration validation failed."

    log "Pulling ${IMAGE_REPOSITORY}:${RELEASE_TAG}"
    "${SMOKE_COMPOSE[@]}" pull web || die "Smoke image pull failed."

    pulled_digest="$(verify_pulled_digest "${RELEASE_TAG}")"

    log "Starting disposable PostgreSQL ${postgres_version}"
    "${SMOKE_COMPOSE[@]}" up -d --wait db \
        || die "Smoke PostgreSQL did not become healthy."

    log "Running migrations against the smoke database"
    "${SMOKE_COMPOSE[@]}" run --rm --no-deps web \
        python manage.py migrate --noinput \
        || die "Smoke migrations failed."

    log "Starting smoke web container"
    "${SMOKE_COMPOSE[@]}" up -d --wait --no-deps web || {
        SMOKE_CONTAINER="$("${SMOKE_COMPOSE[@]}" ps -q web || true)"
        die "Smoke web container did not become healthy."
    }

    SMOKE_CONTAINER="$("${SMOKE_COMPOSE[@]}" ps -q web || true)"

    host_base="http://127.0.0.1:${smoke_port}"
    healthy=0
    for attempt in $(seq 1 15); do
        if curl --fail --silent --show-error --max-time 5 \
            "${host_base}/health" >/dev/null 2>&1; then
            healthy=1
            break
        fi
        sleep 2
    done
    [[ "${healthy}" == "1" ]] \
        || die "Smoke /health check failed at ${host_base}/health."

    curl --fail --silent --show-error --max-time 10 \
        "${host_base}/" >/dev/null \
        || die "Smoke root page check failed at ${host_base}/."

    smoke_teardown 0

    log "Smoke test passed."
    log "Release: ${RELEASE_TAG}"
    log "Digest:  ${pulled_digest}"
    log "URL:     ${host_base} (environment has been torn down)"
}

restore_db_pin() {
    [[ "${DB_PIN_APPLIED}" == "1" && -n "${DB_PREVIOUS_PIN}" ]] || return 0

    set_env_value "${ENV_FILE}" POSTGRES_VERSION "${DB_PREVIOUS_PIN}"
    DB_PIN_APPLIED=0
    log "Restored POSTGRES_VERSION=${DB_PREVIOUS_PIN} in ${ENV_FILE}"
}

rollback_db() {
    local version="$1"

    [[ -n "${version}" ]] || return 1

    set_env_value "${ENV_FILE}" POSTGRES_VERSION "${version}"
    DB_PIN_APPLIED=0
    log "Rolling PostgreSQL back to ${version}."

    "${COMPOSE[@]}" up -d --wait --no-deps db
}

run_db_upgrade() {
    local target_image target_version current_version target_major current_major
    local db_id new_db_id new_version

    # This mode never starts web, but Compose still interpolates its image.
    export MEAL_PROJECT_VERSION="${MEAL_PROJECT_VERSION:-db-upgrade}"

    [[ -f "${ENV_FILE}" ]] \
        || die "Production environment file not found: ${ENV_FILE}"

    DB_PREVIOUS_PIN="$(read_env_value "${ENV_FILE}" POSTGRES_VERSION)"
    [[ -n "${DB_PREVIOUS_PIN}" ]] \
        || die "POSTGRES_VERSION is not set in ${ENV_FILE}."

    if [[ -n "${DB_TARGET_VERSION}" ]]; then
        set_env_value "${ENV_FILE}" POSTGRES_VERSION "${DB_TARGET_VERSION}"
        DB_PIN_APPLIED=1
        log "Updated POSTGRES_VERSION in ${ENV_FILE}: ${DB_PREVIOUS_PIN} -> ${DB_TARGET_VERSION}"
    fi

    "${COMPOSE[@]}" config --quiet || {
        restore_db_pin
        die "Docker Compose configuration validation failed."
    }

    target_image="$(grep -m1 -E '(^|/)postgres:' < <("${COMPOSE[@]}" config --images) || true)"
    [[ -n "${target_image}" ]] || {
        restore_db_pin
        die "Could not determine the target PostgreSQL image from Compose."
    }
    target_version="${target_image##*postgres:}"
    target_version="${target_version%%@*}"
    [[ "${target_version}" =~ ^[0-9]+\.[0-9]+$ ]] || {
        restore_db_pin
        die "PostgreSQL must use an explicit X.Y image tag, got: ${target_image}"
    }
    if [[ -n "${DB_TARGET_VERSION}" && "${target_version}" != "${DB_TARGET_VERSION}" ]]; then
        restore_db_pin
        die "Compose resolved PostgreSQL ${target_version}, expected ${DB_TARGET_VERSION}."
    fi

    db_id="$("${COMPOSE[@]}" ps --status running -q db)"
    [[ -n "${db_id}" ]] || {
        restore_db_pin
        die "PostgreSQL service (db) is not running; refusing an unattended database upgrade."
    }

    current_version="$(docker exec "${db_id}" sh -ec \
        'psql -U "$POSTGRES_USER" -d "$POSTGRES_DB" -tAc "show server_version;"' \
        2>/dev/null | tr -d '[:space:]' || true)"
    # Debian-packaged builds report "18.7 (Debian 18.7-1.pgdg13+5)".
    current_version="${current_version%%(*}"
    [[ "${current_version}" =~ ^[0-9]+\.[0-9]+ ]] || {
        restore_db_pin
        die "Could not determine the running PostgreSQL version."
    }

    target_major="${target_version%%.*}"
    current_major="${current_version%%.*}"
    if [[ "${current_major}" != "${target_major}" ]]; then
        restore_db_pin
        die "Running PostgreSQL ${current_version} but Compose targets ${target_version}. Major upgrades require pg_upgrade and are not automated; change the image only within major ${current_major}."
    fi

    if [[ "${current_version}" == "${target_version}" ]]; then
        log "PostgreSQL is already running ${current_version}; nothing to do."
        DB_PIN_APPLIED=0
        return 0
    fi

    log "Preparing PostgreSQL minor upgrade: ${current_version} -> ${target_version}"
    log "Project directory: ${PROJECT_DIR}"

    if ! confirm "Upgrade PostgreSQL ${current_version} -> ${target_version}?"; then
        restore_db_pin
        log "PostgreSQL upgrade cancelled."
        return 0
    fi

    log "Pulling ${target_image}"
    if ! "${COMPOSE[@]}" pull db; then
        restore_db_pin
        die "PostgreSQL image pull failed; the running database was not changed."
    fi

    mkdir -p -- "${BACKUP_DIR}"
    chmod 700 "${BACKUP_DIR}"
    BACKUP_FILE="${BACKUP_DIR}/meal_project_db_${current_version}_to_${target_version}_$(date '+%Y%m%d_%H%M%S').dump"
    TEMP_BACKUP="$(mktemp "${BACKUP_DIR}/.meal_project_db_upgrade.XXXXXX")"
    chmod 600 "${TEMP_BACKUP}"

    log "Creating PostgreSQL backup before upgrade"
    "${COMPOSE[@]}" exec -T db sh -ec '
        pg_isready -U "$POSTGRES_USER" -d "$POSTGRES_DB" >/dev/null
        pg_dump -U "$POSTGRES_USER" -d "$POSTGRES_DB" -Fc
    ' > "${TEMP_BACKUP}" || {
        restore_db_pin
        die "Database backup failed; upgrade stopped."
    }

    [[ -s "${TEMP_BACKUP}" ]] || {
        restore_db_pin
        die "Database backup is empty; upgrade stopped."
    }
    "${COMPOSE[@]}" exec -T db pg_restore --list < "${TEMP_BACKUP}" >/dev/null || {
        restore_db_pin
        die "Database backup validation failed; upgrade stopped."
    }

    mv -- "${TEMP_BACKUP}" "${BACKUP_FILE}"
    TEMP_BACKUP=""
    log "Backup created and validated: ${BACKUP_FILE}"

    log "Recreating PostgreSQL with ${target_image}"
    if ! "${COMPOSE[@]}" up -d --wait --no-deps db; then
        warn "PostgreSQL did not become healthy on ${target_version}."
        warn "The data volume was not modified; attempting to restore ${current_version}."
        if rollback_db "${current_version}"; then
            die "PostgreSQL upgrade failed; previous version ${current_version} was restored. Backup: ${BACKUP_FILE}"
        fi
        die "PostgreSQL upgrade failed and automatic rollback could not be verified. Backup: ${BACKUP_FILE}. Manual recovery required."
    fi

    # The database is healthy on the target image; the pin is now committed.
    DB_PIN_APPLIED=0

    new_db_id="$("${COMPOSE[@]}" ps -q db)"
    [[ -n "${new_db_id}" ]] || {
        warn "Could not find the recreated PostgreSQL container."
        if rollback_db "${current_version}"; then
            die "PostgreSQL upgrade could not be verified; previous version ${current_version} was restored. Backup: ${BACKUP_FILE}"
        fi
        die "PostgreSQL upgrade could not be verified and automatic rollback failed. Backup: ${BACKUP_FILE}. Manual recovery required."
    }

    new_version="$(docker exec "${new_db_id}" sh -ec \
        'psql -U "$POSTGRES_USER" -d "$POSTGRES_DB" -tAc "show server_version;"' \
        2>/dev/null | tr -d '[:space:]' || true)"
    new_version="${new_version%%(*}"
    if [[ "${new_version}" != "${target_version}" ]]; then
        warn "PostgreSQL reports ${new_version:-unknown} after the upgrade, expected ${target_version}."
        if rollback_db "${current_version}"; then
            die "PostgreSQL upgrade verification failed; previous version ${current_version} was restored. Backup: ${BACKUP_FILE}"
        fi
        die "PostgreSQL upgrade verification and automatic rollback both failed. Backup: ${BACKUP_FILE}. Manual recovery required."
    fi

    DB_PIN_APPLIED=0
    log "PostgreSQL upgraded: ${current_version} -> ${new_version}"
    log "Backup: ${BACKUP_FILE}"
    log "The web service was left running; Django will reconnect on the next request."
}

#
# Traefik upgrade mode (--traefik)
#
# Traefik is a separately managed Compose project. This mode upgrades it to the
# version pinned in traefik/.env, taking a local backup and rolling back
# automatically if the new image does not start correctly.
#

traefik_compose() {
    docker compose \
        --project-directory "${TRAEFIK_DIR}" \
        --env-file "${TRAEFIK_ENV_FILE}" \
        -f "${TRAEFIK_COMPOSE_FILE}" \
        "$@"
}

running_traefik_version() {
    local image tag

    docker inspect traefik >/dev/null 2>&1 || return 1
    image="$(docker inspect --format '{{.Config.Image}}' traefik 2>/dev/null || true)"
    [[ -n "${image}" ]] || return 1

    tag="${image##*:}"
    [[ "${tag}" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]] || return 1
    printf '%s' "${tag}"
}

set_traefik_env_version() {
    local version="$1"

    [[ "${version}" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]] \
        || die "Invalid Traefik version: ${version}."

    set_env_value "${TRAEFIK_ENV_FILE}" TRAEFIK_VERSION "${version}"
}

prune_traefik_backups() {
    local keep="$1" retain total
    local -a dirs to_remove
    local name

    [[ "${keep}" =~ ^[0-9]+$ ]] \
        || die "TRAEFIK_BACKUP_KEEP must be numeric."
    (( keep >= 1 )) \
        || die "TRAEFIK_BACKUP_KEEP must be at least 1."

    [[ -d "${TRAEFIK_BACKUP_DIR}" ]] || return 0

    # Keep room for the snapshot that is about to be created.
    retain=$((keep - 1))

    mapfile -t dirs < <(
        find "${TRAEFIK_BACKUP_DIR}" -mindepth 1 -maxdepth 1 -type d \
            -printf '%f\n' \
            | grep -E '^[0-9]{8}_[0-9]{6}(_[0-9]{2})?$' \
            | sort
    )

    total="${#dirs[@]}"
    (( total > retain )) || return 0

    to_remove=("${dirs[@]:0:total-retain}")
    for name in "${to_remove[@]}"; do
        log "Pruning old Traefik backup: ${name}"
        rm -rf -- "${TRAEFIK_BACKUP_DIR:?}/${name}"
    done
}

create_traefik_backup() {
    local previous="$1" target="$2" stamp base_dir backup_dir attempt

    mkdir -p -- "${TRAEFIK_BACKUP_DIR}"
    chmod 700 "${TRAEFIK_BACKUP_DIR}"

    stamp="$(date '+%Y%m%d_%H%M%S')"
    base_dir="${TRAEFIK_BACKUP_DIR}/${stamp}"
    backup_dir="${base_dir}"
    attempt=0

    # Two runs within the same second must not collide.
    until mkdir -m 700 -- "${backup_dir}" 2>/dev/null; do
        if [[ -d "${backup_dir}" ]]; then
            attempt=$((attempt + 1))
            (( attempt <= 99 )) \
                || die "Could not create a unique Traefik backup directory under ${TRAEFIK_BACKUP_DIR}."
            backup_dir="${base_dir}_$(printf '%02d' "${attempt}")"
        else
            die "Could not create Traefik backup directory: ${backup_dir}"
        fi
    done

    cp -a -- \
        "${TRAEFIK_COMPOSE_FILE}" \
        "${TRAEFIK_DIR}/traefik.yml" \
        "${TRAEFIK_DIR}/dynamic" \
        "${backup_dir}/" \
        || die "Could not copy Traefik configuration to ${backup_dir}."

    cp -a -- "${TRAEFIK_ENV_FILE}" "${backup_dir}/.env" \
        || die "Could not back up ${TRAEFIK_ENV_FILE}."
    chmod 600 "${backup_dir}/.env"

    cp -a -- "${TRAEFIK_DIR}/data/acme.json" "${backup_dir}/acme.json" \
        || die "Could not back up ${TRAEFIK_DIR}/data/acme.json."
    chmod 600 "${backup_dir}/acme.json"

    cat > "${backup_dir}/metadata.txt" <<EOF
backup_timestamp=${stamp}
previous_version=${previous}
target_version=${target}
EOF
    chmod 600 "${backup_dir}/metadata.txt"

    printf '%s' "${backup_dir}"
}

wait_for_traefik_version() {
    local expected="$1" attempt image reported

    for attempt in $(seq 1 30); do
        if [[ "$(docker inspect --format '{{.State.Running}}' traefik 2>/dev/null || true)" == "true" ]]; then
            image="$(docker inspect --format '{{.Config.Image}}' traefik 2>/dev/null || true)"
            if [[ "${image}" == "traefik:${expected}" ]]; then
                reported="$(docker exec traefik traefik version 2>/dev/null \
                    | sed -n 's/^[[:space:]]*Version:[[:space:]]*v\{0,1\}\([0-9][0-9.]*\).*/\1/p' \
                    | head -n 1 || true)"
                if [[ "${reported}" == "${expected#v}" ]]; then
                    printf '%s' "${expected}"
                    return 0
                fi
            fi
        fi
        sleep 2
    done

    return 1
}

restore_traefik_version() {
    local previous="$1" backup_dir="$2"

    warn "Rolling Traefik back to ${previous}."

    if ! set_traefik_env_version "${previous}"; then
        warn "Could not restore TRAEFIK_VERSION=${previous} in ${TRAEFIK_ENV_FILE}."
        return 1
    fi

    traefik_compose up -d --no-deps --force-recreate traefik \
        || warn "Compose reported an error during the Traefik rollback; checking container state anyway."

    if wait_for_traefik_version "${previous}" >/dev/null; then
        log "Traefik rollback verified: ${previous}"
        return 0
    fi

    warn "Traefik rollback could not be verified. Configuration backup: ${backup_dir}"
    return 1
}

check_traefik_routes() {
    local url failed=0

    for url in \
        "https://sshoemake.com/health" \
        "https://sshoemake.com/" \
        "https://www.sshoemake.com/" \
        "https://ha.sshoemake.com/"; do
        log "Checking ${url}"
        if ! curl --fail --silent --show-error --location \
            --retry 3 --retry-delay 5 --retry-connrefused \
            --max-time 15 "${url}" >/dev/null; then
            warn "Public route check failed: ${url}"
            failed=1
        fi
    done

    return "${failed}"
}

run_traefik() {
    local target previous previous_pin backup_dir host_arch image_platform source action

    action="upgrade"
    if [[ "${RECONCILE}" == "1" ]]; then
        action="reconcile"
    fi

    [[ -f "${TRAEFIK_ENV_FILE}" ]] \
        || die "Traefik environment file not found: ${TRAEFIK_ENV_FILE}. Create it from ${TRAEFIK_DIR}/.env.example."
    [[ -f "${TRAEFIK_COMPOSE_FILE}" ]] \
        || die "Traefik Compose file not found: ${TRAEFIK_COMPOSE_FILE}."
    [[ -f "${TRAEFIK_DIR}/traefik.yml" ]] \
        || die "Traefik static configuration not found: ${TRAEFIK_DIR}/traefik.yml."
    [[ -d "${TRAEFIK_DIR}/dynamic" ]] \
        || die "Traefik dynamic configuration directory not found: ${TRAEFIK_DIR}/dynamic."
    [[ -f "${TRAEFIK_DIR}/data/acme.json" ]] \
        || die "Traefik certificate storage not found: ${TRAEFIK_DIR}/data/acme.json."

    previous_pin="$(read_env_value "${TRAEFIK_ENV_FILE}" TRAEFIK_VERSION)"
    [[ "${previous_pin}" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]] \
        || die "TRAEFIK_VERSION is missing or invalid in ${TRAEFIK_ENV_FILE}. Expected vMAJOR.MINOR.PATCH."

    if [[ -n "${TRAEFIK_TARGET_VERSION}" ]]; then
        target="${TRAEFIK_TARGET_VERSION}"
        source="command line"
    else
        target="${previous_pin}"
        source="${TRAEFIK_ENV_FILE}"
    fi
    [[ "${target}" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]] \
        || die "Invalid Traefik target version: ${target}. Expected vMAJOR.MINOR.PATCH."

    if [[ -z "$(read_env_value "${TRAEFIK_ENV_FILE}" TRAEFIK_CF_API_TOKEN)" ]]; then
        warn "TRAEFIK_CF_API_TOKEN is not set in ${TRAEFIK_ENV_FILE}."
    fi

    docker network inspect traefik_public >/dev/null 2>&1 \
        || die "Docker network traefik_public does not exist."

    docker inspect traefik >/dev/null 2>&1 \
        || die "The Traefik container was not found."
    [[ "$(docker inspect --format '{{.State.Running}}' traefik 2>/dev/null || true)" == "true" ]] \
        || die "The Traefik container is not running."

    previous="$(running_traefik_version || true)"
    [[ -n "${previous}" ]] \
        || die "Could not determine the running Traefik version from the container image."

    if [[ "${previous}" == "${target}" ]]; then
        # Keep the pin in sync even when no image change is needed.
        if [[ "${target}" != "${previous_pin}" ]]; then
            set_traefik_env_version "${target}"
            log "Updated TRAEFIK_VERSION in ${TRAEFIK_ENV_FILE}: ${previous_pin} -> ${target}"
        fi
        if [[ "${RECONCILE}" != "1" ]]; then
            log "Traefik is already running ${target}; nothing to do."
            return 0
        fi
        log "Traefik is already running ${target}; reconciling configuration."
    fi

    if [[ "${RECONCILE}" == "1" ]]; then
        log "Traefik reconcile: ${target} (target from ${source})"
        if ! confirm "Reconcile Traefik ${target} from the current configuration?"; then
            log "Traefik reconcile cancelled."
            return 0
        fi
    else
        log "Traefik upgrade: ${previous} -> ${target} (target from ${source})"
        if ! confirm "Upgrade Traefik ${previous} -> ${target}?"; then
            log "Traefik upgrade cancelled."
            return 0
        fi
    fi

    traefik_compose config --quiet \
        || die "Traefik Compose configuration validation failed."

    mkdir -p -- "${TRAEFIK_BACKUP_DIR}"
    chmod 700 "${TRAEFIK_BACKUP_DIR}"

    prune_traefik_backups "${TRAEFIK_BACKUP_KEEP}"

    backup_dir="$(create_traefik_backup "${previous}" "${target}")" \
        || die "Traefik configuration backup failed; no changes were made."
    log "Traefik configuration backed up: ${backup_dir}"

    if [[ "${target}" != "${previous_pin}" ]]; then
        set_traefik_env_version "${target}"
        log "Updated TRAEFIK_VERSION in ${TRAEFIK_ENV_FILE}: ${previous_pin} -> ${target}"
    fi

    # Ensure the running image is available locally so rollback does not depend
    # on network access.
    if ! docker image inspect "traefik:${previous}" >/dev/null 2>&1; then
        log "Pulling previous Traefik image for rollback: traefik:${previous}"
        if ! docker pull "traefik:${previous}"; then
            set_traefik_env_version "${previous_pin}"
            die "Could not retrieve the previous Traefik image; no changes were made."
        fi
    fi

    log "Pulling traefik:${target}"
    if ! traefik_compose pull traefik; then
        set_traefik_env_version "${previous_pin}"
        die "Traefik image pull failed; the running proxy was not changed."
    fi

    case "$(uname -m)" in
        aarch64|arm64) host_arch="arm64" ;;
        x86_64|amd64)  host_arch="amd64" ;;
        *)             host_arch="$(uname -m)" ;;
    esac
    image_platform="$(docker image inspect "traefik:${target}" --format '{{.Os}}/{{.Architecture}}' 2>/dev/null || true)"
    if [[ "${image_platform}" != "linux/${host_arch}" ]]; then
        set_traefik_env_version "${previous_pin}"
        die "Pulled Traefik image platform ${image_platform:-unknown} does not match host linux/${host_arch}; the running proxy was not changed."
    fi

    log "Recreating the Traefik container"
    if ! traefik_compose up -d --no-deps --force-recreate traefik; then
        warn "Traefik recreation failed."
        traefik_compose logs --tail=100 traefik >&2 || true
        if restore_traefik_version "${previous}" "${backup_dir}"; then
            die "Traefik ${action} failed; previous version ${previous} was restored. Backup: ${backup_dir}"
        fi
        die "Traefik ${action} and automatic rollback both failed. Backup: ${backup_dir}. Manual recovery required."
    fi

    if ! wait_for_traefik_version "${target}" >/dev/null; then
        warn "Traefik did not report the expected version ${target}."
        traefik_compose logs --tail=100 traefik >&2 || true
        if restore_traefik_version "${previous}" "${backup_dir}"; then
            die "Traefik ${action} verification failed; previous version ${previous} was restored. Backup: ${backup_dir}"
        fi
        die "Traefik ${action} verification and automatic rollback both failed. Backup: ${backup_dir}. Manual recovery required."
    fi

    log "Traefik ${target} is running."

    if ! check_traefik_routes; then
        warn "One or more public routes did not respond; run ./updates/health.sh to investigate."
    fi

    if [[ "${RECONCILE}" == "1" ]]; then
        log "Traefik reconcile completed successfully."
    else
        log "Traefik upgrade completed successfully."
        log "Previous version: ${previous}"
    fi
    log "Installed version: ${target}"
    log "Backup:          ${backup_dir}"
    log "Certificate storage (data/acme.json) and the traefik_public network were preserved."
}

# Prevent overlapping Meal_Project operations.
mkdir -p -- "${BACKUP_DIR}"
chmod 700 "${BACKUP_DIR}"

exec 9>"${BACKUP_DIR}/operation.lock"

if ! flock -n 9; then
    die "Another Meal_Project operation is already running."
fi

TEMP_BACKUP=""
TEMP_STATE=""
cleanup() {
    if [[ -n "${TEMP_BACKUP}" && -f "${TEMP_BACKUP}" ]]; then
        rm -f -- "${TEMP_BACKUP}"
    fi
    if [[ -n "${TEMP_STATE}" && -f "${TEMP_STATE}" ]]; then
        rm -f -- "${TEMP_STATE}"
    fi
    if [[ -n "${TEMP_SMOKE_DIR}" && -d "${TEMP_SMOKE_DIR}" ]]; then
        rm -rf -- "${TEMP_SMOKE_DIR}"
    fi
}

ON_EXIT_RESTORING=0

on_exit() {
    local code=$?

    # Best-effort pin restore for unexpected exits only. Explicit failure paths
    # in run_db_upgrade already restore the pin with a clear message.
    if [[ "${ON_EXIT_RESTORING}" == "0" && "${DB_PIN_APPLIED}" == "1" ]]; then
        ON_EXIT_RESTORING=1
        restore_db_pin || true
    fi

    if [[ "${SMOKE_ACTIVE}" == "1" ]]; then
        smoke_teardown 1
    fi

    if [[ "${code}" -ne 0 && "${SHOW_WEB_LOGS_ON_ERROR}" == "1" ]]; then
        print_web_logs 80 "${NEW_WEB_ID:-${WEB_ID:-}}"
        log "Recovery options:"
        if [[ -n "${STATE_ROLLBACK_TAG}" && "${STATE_ROLLBACK_TAG}" != "${RELEASE_TAG}" ]]; then
            log "  ./meal_project/compose/deploy.sh --rollback   # returns to ${STATE_ROLLBACK_TAG}"
        fi
        log "  ./meal_project/compose/deploy.sh <known-good-tag>"
        log "  Database backup: ${BACKUP_FILE:-not created}"
    fi

    cleanup
    exit "${code}"
}
trap on_exit EXIT

if [[ "${MODE}" == "db-upgrade" ]]; then
    run_db_upgrade
    exit 0
fi

if [[ "${MODE}" == "smoke" ]]; then
    run_smoke
    exit 0
fi

if [[ "${MODE}" == "traefik" ]]; then
    run_traefik
    exit 0
fi

log "Preparing Meal_Project deployment: ${RELEASE_TAG}"
log "Project directory: ${PROJECT_DIR}"

"${COMPOSE[@]}" config --quiet \
    || die "Docker Compose configuration validation failed."

EXPECTED_IMAGE="${IMAGE_REPOSITORY}:${RELEASE_TAG}"
RESOLVED_IMAGES="$("${COMPOSE[@]}" config --images)"
grep -Fxq "${EXPECTED_IMAGE}" <<< "${RESOLVED_IMAGES}" \
    || die "Compose does not resolve an image to ${EXPECTED_IMAGE}. Check the web image declaration and its variable names."

# Traefik is a separately managed stack. Verify its shared network only;
# this script does not restart or modify Traefik.
docker network inspect traefik_public >/dev/null 2>&1 \
    || die "Docker network traefik_public does not exist."

TRAEFIK_ON_NETWORK="$(
    docker network inspect traefik_public \
        --format '{{range .Containers}}{{println .Name}}{{end}}' |
        grep -i 'traefik' || true
)"
[[ -n "${TRAEFIK_ON_NETWORK}" ]] \
    || die "No Traefik container appears attached to traefik_public."

# Require an existing, running production stack. First deployment is
# intentionally not handled by this script.
DB_ID="$("${COMPOSE[@]}" ps --status running -q db)"
WEB_ID="$("${COMPOSE[@]}" ps --status running -q web)"
[[ -n "${DB_ID}" ]] || die "PostgreSQL service (db) is not running."
[[ -n "${WEB_ID}" ]] || die "Existing web service is not running; refusing an unattended first deployment."

# Snapshot the currently running release before anything is pulled, migrated,
# or recreated. This is the state a failed deployment rolls back to.
PRE_DEPLOY_TAG="$(running_web_tag "${WEB_ID}" || true)"
PRE_DEPLOY_DIGEST="$(running_web_digest "${WEB_ID}" || true)"
if [[ -z "${PRE_DEPLOY_TAG}" ]]; then
    PRE_DEPLOY_TAG="$(read_state_value CURRENT_TAG || true)"
    PRE_DEPLOY_DIGEST="$(read_state_value CURRENT_DIGEST || true)"
fi

EXISTING_ROLLBACK_TAG="$(read_state_value ROLLBACK_TAG || true)"
EXISTING_ROLLBACK_DIGEST="$(read_state_value ROLLBACK_DIGEST || true)"
if [[ -z "${EXISTING_ROLLBACK_TAG}" ]]; then
    EXISTING_ROLLBACK_TAG="$(read_state_value PREVIOUS_TAG || true)"
    EXISTING_ROLLBACK_DIGEST="$(read_state_value PREVIOUS_DIGEST || true)"
fi

if [[ "${MODE}" == "rollback" ]]; then
    STATE_ROLLBACK_TAG="${ROLLBACK_TARGET_TAG}"
    STATE_ROLLBACK_DIGEST="${ROLLBACK_TARGET_DIGEST}"
else
    STATE_ROLLBACK_TAG="${PRE_DEPLOY_TAG}"
    STATE_ROLLBACK_DIGEST="${PRE_DEPLOY_DIGEST}"
    # Redeploying the same tag must not erase an older known-good target.
    if [[ "${STATE_ROLLBACK_TAG}" == "${RELEASE_TAG}" ]] &&
       [[ -n "${EXISTING_ROLLBACK_TAG}" && "${EXISTING_ROLLBACK_TAG}" != "${RELEASE_TAG}" ]]; then
        STATE_ROLLBACK_TAG="${EXISTING_ROLLBACK_TAG}"
        STATE_ROLLBACK_DIGEST="${EXISTING_ROLLBACK_DIGEST}"
    fi
fi

# Confirm before writing state or changing anything.
if [[ "${MODE}" == "rollback" ]]; then
    if ! confirm "Roll back Meal_Project to ${RELEASE_TAG}?"; then
        log "Rollback cancelled."
        exit 0
    fi
else
    if ! confirm "Deploy Meal_Project ${RELEASE_TAG}?"; then
        log "Deployment cancelled."
        exit 0
    fi
fi

PRE_DEPLOY_BACKUP="$(read_state_value BACKUP_FILE || true)"
BACKUP_FILE="${PRE_DEPLOY_BACKUP}"
write_state \
    "${PRE_DEPLOY_TAG}" \
    "${PRE_DEPLOY_DIGEST}" \
    "${STATE_ROLLBACK_TAG}" \
    "${STATE_ROLLBACK_DIGEST}" \
    "${PRE_DEPLOY_BACKUP}" \
    "${WEB_ID}" \
    "$(read_state_value PREVIOUS_TAG || true)" \
    "$(read_state_value PREVIOUS_DIGEST || true)"

if [[ -n "${STATE_ROLLBACK_TAG}" ]]; then
    log "Pre-deploy state saved (rollback target: ${STATE_ROLLBACK_TAG})"
else
    warn "Could not determine a rollback target; --rollback will not be available if this deploy fails."
fi

log "Pre-deployment checks passed."

log "Pulling ${EXPECTED_IMAGE}"
"${COMPOSE[@]}" pull web || die "Image pull failed; the running deployment was not changed."

PULLED_DIGEST="$(verify_pulled_digest "${RELEASE_TAG}")"

# Back up PostgreSQL before running any migrations.
mkdir -p -- "${BACKUP_DIR}"
chmod 700 "${BACKUP_DIR}"
BACKUP_FILE="${BACKUP_DIR}/meal_project_${RELEASE_TAG}_$(date '+%Y%m%d_%H%M%S').dump"
TEMP_BACKUP="$(mktemp "${BACKUP_DIR}/.meal_project_backup.XXXXXX")"
chmod 600 "${TEMP_BACKUP}"

log "Creating PostgreSQL backup"
"${COMPOSE[@]}" exec -T db sh -ec '
    pg_isready -U "$POSTGRES_USER" -d "$POSTGRES_DB" >/dev/null
    pg_dump -U "$POSTGRES_USER" -d "$POSTGRES_DB" -Fc
' > "${TEMP_BACKUP}" || die "Database backup failed; deployment stopped."

[[ -s "${TEMP_BACKUP}" ]] || die "Database backup is empty; deployment stopped."

# Confirm that PostgreSQL can read the custom-format archive.
"${COMPOSE[@]}" exec -T db pg_restore --list < "${TEMP_BACKUP}" >/dev/null \
    || die "Database backup validation failed; deployment stopped."

mv -- "${TEMP_BACKUP}" "${BACKUP_FILE}"
TEMP_BACKUP=""
log "Backup created and validated: ${BACKUP_FILE}"

# Run migrations with the new image, without replacing the running web service.
log "Running Django migrations with ${RELEASE_TAG}"
"${COMPOSE[@]}" run --rm --no-deps web python manage.py migrate --noinput \
    || die "Django migrations failed. The current web container has not been replaced. Review the migration failure and backup before proceeding."

# Recreate only the web service. Do not run compose down or restart the DB.
SHOW_WEB_LOGS_ON_ERROR=1
log "Recreating web service"
"${COMPOSE[@]}" up -d --no-deps --force-recreate web \
    || die "Web service recreation failed. Database backup: ${BACKUP_FILE}"

# Wait for the container to be running and for its Docker healthcheck,
# if one is defined, to pass.
log "Checking new web container"
NEW_WEB_ID=""
for attempt in $(seq 1 30); do
    NEW_WEB_ID="$("${COMPOSE[@]}" ps -q web)"
    if [[ -n "${NEW_WEB_ID}" ]] &&
       [[ "$(docker inspect --format '{{.State.Running}}' "${NEW_WEB_ID}" 2>/dev/null || true)" == "true" ]]; then
        HEALTH_STATUS="$(docker inspect --format '{{if .State.Health}}{{.State.Health.Status}}{{else}}no-healthcheck{{end}}' "${NEW_WEB_ID}")"
        [[ "${HEALTH_STATUS}" != "unhealthy" ]] \
            || die "Web container reports unhealthy. Database backup: ${BACKUP_FILE}"
        [[ "${HEALTH_STATUS}" != "starting" ]] && break
    fi
    sleep 2
done

[[ -n "${NEW_WEB_ID}" ]] || die "Could not find the recreated web container."
[[ "$(docker inspect --format '{{.State.Running}}' "${NEW_WEB_ID}")" == "true" ]] \
    || die "New web container is not running. Database backup: ${BACKUP_FILE}"

HEALTH_STATUS="$(docker inspect --format '{{if .State.Health}}{{.State.Health.Status}}{{else}}no-healthcheck{{end}}' "${NEW_WEB_ID}")"
[[ "${HEALTH_STATUS}" != "unhealthy" && "${HEALTH_STATUS}" != "starting" ]] \
    || die "Web container did not become healthy (status: ${HEALTH_STATUS}). Database backup: ${BACKUP_FILE}"

if [[ "${HEALTH_STATUS}" == "no-healthcheck" ]]; then
    warn "Web image has no Docker healthcheck; deployment is gating on container-running only."
else
    log "Docker healthcheck passed: ${HEALTH_STATUS}"
fi

if [[ -n "${HEALTHCHECK_URL}" ]]; then
    check_public_https "${HEALTHCHECK_URL}"
    if [[ "${SKIP_VERSION_CHECK}" == "1" ]]; then
        warn "MEAL_PROJECT_SKIP_VERSION_CHECK=1 set; public version verification was skipped."
    else
        check_public_version "${HEALTHCHECK_URL}" "${RELEASE_TAG}"
    fi
else
    warn "MEAL_PROJECT_HEALTHCHECK_URL is not set; public HTTPS verification was skipped."
fi

PREVIOUS_TAG="${PRE_DEPLOY_TAG}"
PREVIOUS_DIGEST="${PRE_DEPLOY_DIGEST}"
if [[ "${PREVIOUS_TAG}" == "${RELEASE_TAG}" ]]; then
    PREVIOUS_TAG="$(read_state_value PREVIOUS_TAG || true)"
    PREVIOUS_DIGEST="$(read_state_value PREVIOUS_DIGEST || true)"
fi

write_state \
    "${RELEASE_TAG}" \
    "${PULLED_DIGEST}" \
    "${STATE_ROLLBACK_TAG}" \
    "${STATE_ROLLBACK_DIGEST}" \
    "${BACKUP_FILE}" \
    "${NEW_WEB_ID}" \
    "${PREVIOUS_TAG}" \
    "${PREVIOUS_DIGEST}"

log "Deployment completed successfully."
log "Release:  ${RELEASE_TAG}"
log "Image:    ${EXPECTED_IMAGE}"
log "Digest:   ${PULLED_DIGEST}"
log "Web ID:   ${NEW_WEB_ID}"
log "Backup:   ${BACKUP_FILE}"
log "State:    ${STATE_FILE}"
log "PostgreSQL and the independently managed Traefik service were left running."
