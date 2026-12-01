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

# Logs go to stderr so stdout capture (for example, PULLED_DIGEST) stays clean.
log()  { printf '[%s] %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*" >&2; }
die()  { log "ERROR: $*"; exit 1; }
warn() { log "WARNING: $*"; }

usage() {
    cat <<'EOF'
Usage:
  ./meal_project/compose/deploy.sh <release-tag>
  ./meal_project/compose/deploy.sh --rollback

Examples:
  ./meal_project/compose/deploy.sh v2.4.0
  ./meal_project/compose/deploy.sh --rollback

Optional environment variables:
  MEAL_PROJECT_BACKUP_DIR        Backup/state directory (default: ~/backups/meal_project)
  MEAL_PROJECT_HEALTHCHECK_URL   Public HTTPS base URL to check after deployment
  MEAL_PROJECT_SKIP_DIGEST_VERIFY  Set to 1 to bypass image digest verification (emergency only)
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

if [[ $# -eq 1 && "$1" == "--rollback" ]]; then
    MODE="rollback"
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
}

on_exit() {
    local code=$?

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
