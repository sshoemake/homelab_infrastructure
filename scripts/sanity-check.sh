#!/usr/bin/env bash
#
# Host sanity validation for the homelab infrastructure repository.
#
# Read-only: validates the checkout and Compose configuration. --runtime also
# inspects running containers and local endpoints; it never changes them.
#
# Usage:
#   ./scripts/sanity-check.sh              Repo checks + available host Compose checks
#   ./scripts/sanity-check.sh --host       Require host .env files and validate all stacks
#   ./scripts/sanity-check.sh --repo       Repository-only checks (no host .env/Docker)
#   ./scripts/sanity-check.sh --runtime    Also verify running containers and local endpoints
#   ./scripts/sanity-check.sh --no-strict  Do not make warnings fatal
#   ./scripts/sanity-check.sh --no-shellcheck
#   ./scripts/sanity-check.sh --verbose
#   ./scripts/sanity-check.sh --help

set -Eeuo pipefail
IFS=$'\n\t'

readonly SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
readonly REPO_ROOT="$(cd -- "${SCRIPT_DIR}/.." && pwd)"
readonly CHECK_SH="${SCRIPT_DIR}/check.sh"
readonly MEAL_STATE_FILE="${MEAL_PROJECT_BACKUP_DIR:-${HOME}/backups/meal_project}/deploy.state"

MODE="auto"
RUNTIME=0
STRICT=1
RUN_SHELLCHECK=1
VERBOSE=0
FAILURES=0
WARNINGS=0
TEMP_ENV=""

readonly HOST_ENV_FILES=(
    "portainer/compose/.env"
    "meal_project/compose/.env.prod"
    "traefik/.env"
    "homeassistant/compose/.env"
)

log()  { printf '%s\n' "$*"; }
ok()   { printf '  ok   %s\n' "$*"; }
skip() { printf '  skip %s\n' "$*"; }
note() { printf '  note %s\n' "$*"; }
warn() {
    printf '  warn %s\n' "$*" >&2
    WARNINGS=$((WARNINGS + 1))
}
fail() {
    printf '  FAIL %s\n' "$*" >&2
    FAILURES=$((FAILURES + 1))
}
section() { printf '\n== %s ==\n' "$*"; }
die() {
    printf 'ERROR: %s\n' "$*" >&2
    exit 1
}

cleanup() {
    if [[ -n "${TEMP_ENV}" ]]; then
        rm -f -- "${TEMP_ENV}"
    fi
}
trap cleanup EXIT

usage() {
    cat <<'USAGE'
Usage:
  ./scripts/sanity-check.sh              Repo checks + available host Compose checks
  ./scripts/sanity-check.sh --host       Require host .env files and validate all stacks
  ./scripts/sanity-check.sh --repo       Repository-only checks (no host .env/Docker)
  ./scripts/sanity-check.sh --runtime    Also verify running containers and local endpoints
  ./scripts/sanity-check.sh --no-strict  Do not make warnings fatal
  ./scripts/sanity-check.sh --no-shellcheck
  ./scripts/sanity-check.sh --verbose
  ./scripts/sanity-check.sh --help

Default mode validates the repository, then validates every Compose stack whose
host .env file exists. Use --host on the M2 to require all host files, or --repo
on a fresh checkout where the .env files are intentionally absent.

The script never pulls images, starts containers, or edits files. --runtime only
inspects existing containers and local endpoints.
USAGE
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        --host)          MODE="host" ;;
        --repo)          MODE="repo" ;;
        --runtime)       RUNTIME=1 ;;
        --strict)        STRICT=1 ;;
        --no-strict)     STRICT=0 ;;
        --no-shellcheck) RUN_SHELLCHECK=0 ;;
        --verbose|-v)    VERBOSE=1 ;;
        --help|-h)       usage; exit 0 ;;
        *)               die "Unknown option: $1. Run --help for usage." ;;
    esac
    shift
done

cd -- "${REPO_ROOT}" || die "Could not enter repository root: ${REPO_ROOT}"

git rev-parse --is-inside-work-tree >/dev/null 2>&1 \
    || die "Not inside a Git working tree: ${REPO_ROOT}"

ANY_HOST_ENVS=0
ALL_HOST_ENVS=1
for env_file in "${HOST_ENV_FILES[@]}"; do
    if [[ -f "${env_file}" ]]; then
        ANY_HOST_ENVS=1
    else
        ALL_HOST_ENVS=0
    fi
done

show_repository() {
    local dirty

    section "Repository"
    log "  root:   ${REPO_ROOT}"
    log "  branch: $(git rev-parse --abbrev-ref HEAD)"
    log "  commit: $(git rev-parse --short HEAD)"

    dirty="$(git status --porcelain)"
    if [[ -z "${dirty}" ]]; then
        ok "working tree is clean"
    else
        note "working tree has uncommitted changes"
        printf '%s\n' "${dirty}" | sed 's/^/         /'
    fi
}

run_repository_checks() {
    local -a args=()

    section "Repository checks"
    if [[ ! -f "${CHECK_SH}" ]]; then
        fail "missing validation script: ${CHECK_SH}"
        return 0
    fi

    if [[ "${MODE}" == "host" ]]; then
        args+=(--host)
    elif [[ "${MODE}" == "auto" && "${ALL_HOST_ENVS}" == "1" ]]; then
        args+=(--host)
    fi
    if [[ "${STRICT}" == "1" ]]; then
        args+=(--strict)
    fi
    if [[ "${RUN_SHELLCHECK}" == "0" ]]; then
        args+=(--no-shellcheck)
    fi
    if [[ "${VERBOSE}" == "1" ]]; then
        args+=(--verbose)
    fi

    if ! bash "${CHECK_SH}" "${args[@]}"; then
        fail "scripts/check.sh reported problems"
    fi
}

check_host_prerequisites() {
    local cmd

    section "Host prerequisites"
    if (( BASH_VERSINFO[0] < 4 )); then
        fail "bash 4 or newer is required (found ${BASH_VERSION})"
    else
        ok "bash ${BASH_VERSION%%(*}"
    fi

    for cmd in docker curl flock jq python3 sha256sum; do
        if command -v "${cmd}" >/dev/null 2>&1; then
            ok "${cmd}"
        else
            fail "required command not found: ${cmd}"
        fi
    done

    if command -v docker >/dev/null 2>&1; then
        if docker compose version >/dev/null 2>&1; then
            ok "docker compose v2"
        else
            fail "docker compose v2 is required"
        fi
    fi
}

compose_check() {
    local label="$1"
    local out
    shift

    if out="$("$@" 2>&1)"; then
        if [[ -n "${out}" ]]; then
            warn "${label} produced configuration warnings"
            printf '%s\n' "${out}" >&2
        else
            ok "${label}"
        fi
    else
        fail "${label}"
        printf '%s\n' "${out}" >&2
    fi
}

available_env() {
    local env_file="$1"

    if [[ -f "${env_file}" ]]; then
        return 0
    fi

    if [[ "${MODE}" == "host" ]]; then
        fail "missing host environment file: ${env_file}"
    else
        skip "missing host environment file: ${env_file}"
    fi
    return 1
}

meal_postgres_version() {
    local version="18.7" line

    if [[ -f "meal_project/compose/.env.prod" ]]; then
        line="$(sed -n 's/^POSTGRES_VERSION=//p' meal_project/compose/.env.prod | tail -n 1)"
        if [[ -n "${line}" ]]; then
            version="${line}"
        fi
    fi
    printf '%s' "${version}"
}

check_compose() {
    local meal_image meal_version postgres_version

    section "Compose configuration"
    if [[ "${MODE}" == "repo" ]]; then
        skip "disabled by --repo"
        return 0
    fi
    if [[ "${MODE}" == "auto" && "${ANY_HOST_ENVS}" == "0" ]]; then
        skip "no host .env files found; run on the M2 or use --host"
        return 0
    fi
    if ! command -v docker >/dev/null 2>&1; then
        skip "Docker Compose validation (docker is not installed)"
        return 0
    fi
    if ! docker compose version >/dev/null 2>&1; then
        skip "Docker Compose validation (Compose v2 is unavailable)"
        return 0
    fi

    if available_env "portainer/compose/.env"; then
        compose_check "Portainer" docker compose \
            --project-directory portainer/compose \
            --env-file portainer/compose/.env \
            -f portainer/compose/docker-compose.yml config --quiet
    fi

    if available_env "meal_project/compose/.env.prod"; then
        meal_image="${MEAL_PROJECT_IMAGE:-ghcr.io/sshoemake/meal_project}"
        meal_version="${MEAL_PROJECT_VERSION:-}"
        if [[ -z "${meal_version}" && -f "${MEAL_STATE_FILE}" ]]; then
            meal_version="$(sed -n 's/^CURRENT_TAG=//p' "${MEAL_STATE_FILE}" | tail -n 1)"
        fi
        if [[ -z "${meal_version}" ]]; then
            meal_version="v0.0.0"
            note "Meal Project current tag unavailable; validating with v0.0.0"
        fi

        compose_check "Meal Project production" env \
            MEAL_PROJECT_IMAGE="${meal_image}" \
            MEAL_PROJECT_VERSION="${meal_version}" \
            docker compose \
            --project-directory meal_project \
            --env-file meal_project/compose/.env.prod \
            -p compose \
            -f meal_project/compose/docker-compose.yml \
            -f meal_project/compose/docker-compose.prod.yml config --quiet

        postgres_version="$(meal_postgres_version)"
        TEMP_ENV="$(mktemp "${TMPDIR:-/tmp}/homelab-sanity-smoke.XXXXXX")"
        chmod 600 "${TEMP_ENV}"
        cat > "${TEMP_ENV}" <<EOF
MEAL_PROJECT_IMAGE=${meal_image}
MEAL_PROJECT_VERSION=${meal_version}
POSTGRES_VERSION=${postgres_version}
SMOKE_DJANGO_SECRET_KEY=sanity-check-only
SMOKE_POSTGRES_DB=sanity_check
SMOKE_POSTGRES_USER=sanity_check
SMOKE_POSTGRES_PASSWORD=sanity-check-only
SMOKE_PORT=8001
EOF

        compose_check "Meal Project smoke" docker compose \
            --project-directory meal_project \
            --env-file "${TEMP_ENV}" \
            -p meal-project-smoke \
            -f meal_project/compose/docker-compose.smoke.yml config --quiet

        rm -f -- "${TEMP_ENV}"
        TEMP_ENV=""
    fi

    if available_env "traefik/.env"; then
        compose_check "Traefik" docker compose \
            --project-directory traefik \
            --env-file traefik/.env \
            -f traefik/docker-compose.yml config --quiet
    fi

    if available_env "homeassistant/compose/.env"; then
        compose_check "Home Assistant" docker compose \
            --project-directory homeassistant/compose \
            --env-file homeassistant/compose/.env \
            -f homeassistant/compose/docker-compose.yml config --quiet
    fi
}

check_runtime() {
    local container running image

    section "Runtime"
    if ! command -v docker >/dev/null 2>&1; then
        fail "docker is not installed"
        return 0
    fi
    if ! docker info >/dev/null 2>&1; then
        fail "Docker daemon is not reachable"
        return 0
    fi
    ok "Docker daemon reachable"

    for container in portainer traefik homeassistant myapp-db compose-web-1; do
        if ! docker inspect "${container}" >/dev/null 2>&1; then
            skip "${container} is not present"
            continue
        fi

        running="$(docker inspect --format '{{.State.Running}}' "${container}" 2>/dev/null || true)"
        image="$(docker inspect --format '{{.Config.Image}}' "${container}" 2>/dev/null || true)"
        if [[ "${running}" == "true" ]]; then
            ok "${container} is running (${image})"
        else
            fail "${container} is not running"
        fi
    done

    if ! command -v curl >/dev/null 2>&1; then
        skip "local endpoint checks (curl is not installed)"
        return 0
    fi

    if curl --insecure --fail --silent --show-error --max-time 5 \
        https://127.0.0.1:9443/api/status >/dev/null 2>&1; then
        ok "Portainer API"
    else
        fail "Portainer API did not respond"
    fi

    if curl --fail --silent --show-error --max-time 5 \
        http://127.0.0.1:8123/ >/dev/null 2>&1; then
        ok "Home Assistant HTTP"
    else
        fail "Home Assistant HTTP did not respond"
    fi
}

show_repository
run_repository_checks

if [[ "${MODE}" == "host" ]]; then
    check_host_prerequisites
elif [[ "${MODE}" == "auto" && "${ANY_HOST_ENVS}" == "1" ]]; then
    check_host_prerequisites
else
    section "Host prerequisites"
    skip "no host .env files found; run on the M2 or use --host"
fi

check_compose

if [[ "${RUNTIME}" == "1" ]]; then
    check_runtime
fi

printf '\n'
if [[ "${FAILURES}" -gt 0 ]]; then
    printf 'Sanity check failed: %s error(s), %s warning(s).\n' "${FAILURES}" "${WARNINGS}" >&2
    exit 1
fi

if [[ "${STRICT}" == "1" && "${WARNINGS}" -gt 0 ]]; then
    printf 'Sanity check failed in --strict mode: %s warning(s).\n' "${WARNINGS}" >&2
    exit 1
fi

if [[ "${WARNINGS}" -gt 0 ]]; then
    printf 'Sanity check passed with %s warning(s).\n' "${WARNINGS}"
else
    printf 'Sanity check passed.\n'
fi
