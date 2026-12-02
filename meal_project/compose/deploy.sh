#!/usr/bin/env bash
#
# Deploy a versioned Meal_Project release to the Odroid host.
#
# Run from the infrastructure repository root:
#   ./meal_project/compose/deploy.sh v2.4.0
#
# Roll back to the previously deployed release recorded in state:
#   ./meal_project/compose/deploy.sh --rollback
#
# Opt-in pre-deploy smoke test against a throwaway database on loopback:
#   ./meal_project/compose/deploy.sh --smoke v2.4.0
#
# Apply a PostgreSQL minor image upgrade pinned in Compose (backs up first):
#   ./meal_project/compose/deploy.sh --db-upgrade
#
# Optional public HTTPS check base URL ("/health" and "/" are checked):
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
set -Eeuo pipefail
IFS=$'\n\t'

readonly SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
readonly PROJECT_DIR="$(cd -- "${SCRIPT_DIR}/.." && pwd)"
readonly COMPOSE_BASE="${PROJECT_DIR}/compose/docker-compose.yml"
readonly COMPOSE_PROD="${PROJECT_DIR}/compose/docker-compose.prod.yml"
readonly ENV_FILE="${PROJECT_DIR}/compose/.env.prod"
readonly IMAGE_REPOSITORY="ghcr.io/sshoemake/meal_project"
readonly GITHUB_REPO="sshoemake/Meal_Project"
readonly BACKUP_DIR="${MEAL_PROJECT_BACKUP_DIR:-${HOME}/backups/meal_project}"
readonly HEALTHCHECK_URL="${MEAL_PROJECT_HEALTHCHECK_URL:-https://sshoemake.com/}"
readonly STATE_FILE="${BACKUP_DIR}/deploy.state"
readonly SKIP_DIGEST_VERIFY="${MEAL_PROJECT_SKIP_DIGEST_VERIFY:-0}"
readonly SMOKE_COMPOSE_FILE="${PROJECT_DIR}/compose/docker-compose.smoke.yml"
readonly SMOKE_PROJECT_NAME="meal-project-smoke"

# Logs go to stderr so stdout capture (for example, PULLED_DIGEST) stays clean.
log()  { printf '[%s] %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*" >&2; }
die()  { log "ERROR: $*"; exit 1; }
warn() { log "WARNING: $*"; }

usage() {
    cat <<'EOF'
Usage:
  ./meal_project/compose/deploy.sh <release-tag>
  ./meal_project/compose/deploy.sh --rollback
  ./meal_project/compose/deploy.sh --smoke <release-tag>
  ./meal_project/compose/deploy.sh --db-upgrade

Examples:
  ./meal_project/compose/deploy.sh v2.4.0
  ./meal_project/compose/deploy.sh --rollback
  ./meal_project/compose/deploy.sh --smoke v2.4.0
  ./meal_project/compose/deploy.sh --db-upgrade

The --smoke mode runs the release image with production settings against a
throwaway PostgreSQL instance on loopback only. It does not touch production
and tears itself down when finished.

The --db-upgrade mode recreates only the PostgreSQL service using the image
pinned in Compose (POSTGRES_VERSION in .env.prod). It takes and validates a
backup first, refuses major-version changes, and leaves the web service running.
It does not deploy an application release.

Optional environment variables:
  MEAL_PROJECT_BACKUP_DIR        Backup/state directory (default: ~/backups/meal_project)
  MEAL_PROJECT_HEALTHCHECK_URL   Public HTTPS base URL to check after deployment
  MEAL_PROJECT_SKIP_DIGEST_VERIFY  Set to 1 to bypass image digest verification (emergency only)
  MEAL_PROJECT_SMOKE_PORT        Loopback port for --smoke (default: 8001)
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
ROLLBACK_SOURCE_DIGEST=""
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

if [[ $# -eq 1 && "$1" == "--rollback" ]]; then
    MODE="rollback"
elif [[ $# -eq 1 && "$1" == "--db-upgrade" ]]; then
    MODE="db-upgrade"
elif [[ $# -eq 2 && "$1" == "--smoke" ]]; then
    MODE="smoke"
    RELEASE_TAG="$2"
    require_release_tag "${RELEASE_TAG}"
elif [[ $# -eq 1 && "$1" == "--smoke" ]]; then
    usage
    exit 2
elif [[ $# -eq 1 ]]; then
    RELEASE_TAG="$1"
    require_release_tag "${RELEASE_TAG}"
else
    usage
    exit 2
fi

for command in docker curl flock seq grep mktemp python3; do
    command -v "${command}" >/dev/null 2>&1 || die "Required command not found: ${command}"
done

docker compose version >/dev/null 2>&1 || die "Docker Compose v2 is required."

[[ -f "${COMPOSE_BASE}" ]] || die "Compose file not found: ${COMPOSE_BASE}"
[[ -f "${COMPOSE_PROD}" ]] || die "Production Compose file not found: ${COMPOSE_PROD}"
[[ -f "${ENV_FILE}" ]] || die "Environment file not found: ${ENV_FILE}"

if [[ "${MODE}" == "rollback" ]]; then
    ROLLBACK_SOURCE_TAG="$(read_state_value CURRENT_TAG || true)"
    [[ -n "${ROLLBACK_SOURCE_TAG}" ]] || die "No CURRENT_TAG found in ${STATE_FILE}; cannot roll back."
    ROLLBACK_SOURCE_DIGEST="$(read_state_value CURRENT_DIGEST || true)"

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

run_db_upgrade() {
    local target_image target_version current_version target_major current_major
    local db_id new_db_id new_version

    # This mode never starts web, but Compose still interpolates its image.
    export MEAL_PROJECT_VERSION="${MEAL_PROJECT_VERSION:-db-upgrade}"

    [[ -f "${ENV_FILE}" ]] \
        || die "Production environment file not found: ${ENV_FILE}"

    "${COMPOSE[@]}" config --quiet \
        || die "Docker Compose configuration validation failed."

    target_image="$("${COMPOSE[@]}" config --images | grep -m1 -E '(^|/)postgres:' || true)"
    [[ -n "${target_image}" ]] \
        || die "Could not determine the target PostgreSQL image from Compose."
    target_version="${target_image##*postgres:}"
    target_version="${target_version%%@*}"
    [[ "${target_version}" =~ ^[0-9]+\.[0-9]+$ ]] \
        || die "PostgreSQL must use an explicit X.Y image tag, got: ${target_image}"

    db_id="$("${COMPOSE[@]}" ps --status running -q db)"
    [[ -n "${db_id}" ]] \
        || die "PostgreSQL service (db) is not running; refusing an unattended database upgrade."

    current_version="$(docker exec "${db_id}" sh -ec \
        'psql -U "$POSTGRES_USER" -d "$POSTGRES_DB" -tAc "show server_version;"' \
        2>/dev/null | tr -d '[:space:]' || true)"
    # Debian-packaged builds report "18.7 (Debian 18.7-1.pgdg13+5)".
    current_version="${current_version%%(*}"
    [[ "${current_version}" =~ ^[0-9]+\.[0-9]+ ]] \
        || die "Could not determine the running PostgreSQL version."

    target_major="${target_version%%.*}"
    current_major="${current_version%%.*}"
    if [[ "${current_major}" != "${target_major}" ]]; then
        die "Running PostgreSQL ${current_version} but Compose targets ${target_version}. Major upgrades require pg_upgrade and are not automated; change the image only within major ${current_major}."
    fi

    if [[ "${current_version}" == "${target_version}" ]]; then
        log "PostgreSQL is already running ${current_version}; nothing to do."
        return 0
    fi

    log "Preparing PostgreSQL minor upgrade: ${current_version} -> ${target_version}"
    log "Project directory: ${PROJECT_DIR}"

    log "Pulling ${target_image}"
    "${COMPOSE[@]}" pull db \
        || die "PostgreSQL image pull failed; no changes were made."

    mkdir -p -- "${BACKUP_DIR}"
    chmod 700 "${BACKUP_DIR}"
    BACKUP_FILE="${BACKUP_DIR}/meal_project_db_${current_version}_to_${target_version}_$(date '+%Y%m%d_%H%M%S').dump"
    TEMP_BACKUP="$(mktemp "${BACKUP_DIR}/.meal_project_db_upgrade.XXXXXX")"
    chmod 600 "${TEMP_BACKUP}"

    log "Creating PostgreSQL backup before upgrade"
    "${COMPOSE[@]}" exec -T db sh -ec '
        pg_isready -U "$POSTGRES_USER" -d "$POSTGRES_DB" >/dev/null
        pg_dump -U "$POSTGRES_USER" -d "$POSTGRES_DB" -Fc
    ' > "${TEMP_BACKUP}" || die "Database backup failed; upgrade stopped."

    [[ -s "${TEMP_BACKUP}" ]] \
        || die "Database backup is empty; upgrade stopped."
    "${COMPOSE[@]}" exec -T db pg_restore --list < "${TEMP_BACKUP}" >/dev/null \
        || die "Database backup validation failed; upgrade stopped."

    mv -- "${TEMP_BACKUP}" "${BACKUP_FILE}"
    TEMP_BACKUP=""
    log "Backup created and validated: ${BACKUP_FILE}"

    log "Recreating PostgreSQL with ${target_image}"
    if ! "${COMPOSE[@]}" up -d --wait --no-deps db; then
        warn "PostgreSQL did not become healthy on ${target_version}."
        warn "The data volume was not modified. To return to ${current_version}, set POSTGRES_VERSION=${current_version} in ${ENV_FILE} and recreate the db service."
        die "PostgreSQL upgrade failed. Backup: ${BACKUP_FILE}"
    fi

    new_db_id="$("${COMPOSE[@]}" ps -q db)"
    [[ -n "${new_db_id}" ]] \
        || die "Could not find the recreated PostgreSQL container. Backup: ${BACKUP_FILE}"

    new_version="$(docker exec "${new_db_id}" sh -ec \
        'psql -U "$POSTGRES_USER" -d "$POSTGRES_DB" -tAc "show server_version;"' \
        2>/dev/null | tr -d '[:space:]' || true)"
    new_version="${new_version%%(*}"
    [[ "${new_version}" == "${target_version}" ]] \
        || die "PostgreSQL reports ${new_version:-unknown} after the upgrade, expected ${target_version}. Backup: ${BACKUP_FILE}"

    log "PostgreSQL upgraded: ${current_version} -> ${new_version}"
    log "Backup: ${BACKUP_FILE}"
    log "The web service was left running; Django will reconnect on the next request."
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

on_exit() {
    local code=$?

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

log "Preparing Meal_Project deployment: ${RELEASE_TAG}"
log "Project directory: ${PROJECT_DIR}"

"${COMPOSE[@]}" config --quiet \
    || die "Docker Compose configuration validation failed."

EXPECTED_IMAGE="${IMAGE_REPOSITORY}:${RELEASE_TAG}"
RESOLVED_IMAGES="$("${COMPOSE[@]}" config --images)"
printf '%s\n' "${RESOLVED_IMAGES}" | grep -Fxq "${EXPECTED_IMAGE}" \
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
