#!/usr/bin/env bash
#
# Converge the Odroid M2 to a tagged infrastructure release.
#
# Usage:
#   ./deploy/converge.sh 1.2.3 --yes
#   ./deploy/converge.sh --plan [1.2.3]
#   ./deploy/converge.sh --rollback --yes
#   ./deploy/converge.sh --check
#   ./deploy/converge.sh --help
#
# The production checkout is moved to the release tag, validated, and only the
# stacks whose files changed are reconciled. Traefik is applied last because it
# is the shared ingress; the cron wrapper and crontab are installed after a
# successful health check.
#
# A failed converge returns to the previous commit, re-applies the changed
# stacks in reverse order, health-checks the host, records the failed tag, and
# pauses automatic deploys if rollback cannot be verified.

set -Eeuo pipefail
IFS=$'\n\t'
umask 077

readonly SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
readonly REPO_ROOT="${HOMELAB_CONVERGE_ROOT:-$(cd -- "${SCRIPT_DIR}/.." && pwd)}"
readonly STATE_DIR="${HOMELAB_STATE_DIR:-${HOME}/.local/state/homelab}"
readonly STATE_FILE="${STATE_DIR}/infra_deploy.state"
readonly LOCK_FILE="${STATE_DIR}/deploy.lock"
readonly PAUSE_FILE="${STATE_DIR}/deploy.pause"
readonly LOG_FILE="${STATE_DIR}/deploy.log"
readonly MEAL_STATE_FILE="${MEAL_PROJECT_BACKUP_DIR:-${HOME}/backups/meal_project}/deploy.state"

readonly PORTAINER_DEPLOY="${REPO_ROOT}/portainer/deploy.sh"
readonly MEAL_DEPLOY="${REPO_ROOT}/meal_project/compose/deploy.sh"
readonly HA_DEPLOY="${REPO_ROOT}/homeassistant/deploy.sh"
readonly TRAEFIK_DEPLOY="${REPO_ROOT}/traefik/deploy.sh"
readonly INSTALL_SCRIPT="${REPO_ROOT}/deploy/install.sh"
readonly HEALTH_SCRIPT="${REPO_ROOT}/updates/health.sh"
readonly NOTIFY_SCRIPT="${REPO_ROOT}/notifications/notify.sh"
readonly CRONTAB_FILE="${REPO_ROOT}/cron/odroidm2.crontab"
readonly SANITY_SCRIPT="${REPO_ROOT}/scripts/sanity-check.sh"

readonly TAG_PATTERN='^[0-9]+\.[0-9]+\.[0-9]+$'
readonly HEALTH_ATTEMPTS=3
readonly HEALTH_DELAY=15

ACTION="apply"
TARGET_TAG=""
ASSUME_YES=0
FORCE=0
INSTALL_CRONTAB=1

TARGET_COMMIT=""
PREVIOUS_TAG=""
PREVIOUS_COMMIT=""
OLD_PREVIOUS_TAG=""
OLD_PREVIOUS_COMMIT=""
EXISTING_FAILED_TAG=""
AUTO_ROLLBACK=1
APPLY_ACTIVE=0
ROLLBACK_DONE=0
STACKS_APPLIED=0

SNAPSHOT_FILE=""
if [[ -n "${HOMELAB_CONVERGE_SNAPSHOT_FILE:-}" \
    && "${BASH_SOURCE[0]}" == "${HOMELAB_CONVERGE_SNAPSHOT_FILE}" ]]; then
    SNAPSHOT_FILE="${HOMELAB_CONVERGE_SNAPSHOT_FILE}"
fi
readonly SNAPSHOT_FILE

declare -A STACK_CHANGED=(
    [portainer]=0
    [meal]=0
    [homeassistant]=0
    [traefik]=0
)

log() {
    local line
    line="[$(date '+%Y-%m-%d %H:%M:%S')] $*"
    printf '%s\n' "${line}"
    mkdir -p -- "${STATE_DIR}" 2>/dev/null || true
    printf '%s\n' "${line}" >> "${LOG_FILE}" 2>/dev/null || true
}

warn() { log "WARNING: $*"; }
die()  { log "ERROR: $*"; exit 1; }

# Run mutating actions from a snapshot outside the working tree. A converge
# checks out a release, which replaces this file while bash is still reading it;
# bash reads scripts in chunks, so executing the checkout copy in place can
# resume at the wrong byte offset. The snapshot is removed on exit.
snapshot_and_reexec() {
    local snapshot

    [[ -n "${SNAPSHOT_FILE}" ]] && return 0

    mkdir -p -- "${STATE_DIR}"
    chmod 700 "${STATE_DIR}" 2>/dev/null || true

    snapshot="$(mktemp "${STATE_DIR}/.converge.XXXXXX")"
    cp -- "${BASH_SOURCE[0]}" "${snapshot}"
    chmod 700 "${snapshot}"

    # Child processes inherit this marker. Only the process whose BASH_SOURCE
    # matches the recorded snapshot may treat itself as the running snapshot.
    export HOMELAB_CONVERGE_SNAPSHOT_FILE="${snapshot}"
    export HOMELAB_CONVERGE_ROOT="${REPO_ROOT}"
    exec bash "${snapshot}" "$@"
}

usage() {
    cat <<'USAGE'
Usage:
  ./deploy/converge.sh <MAJOR.MINOR.PATCH> [--yes] [--no-crontab]
  ./deploy/converge.sh --plan [MAJOR.MINOR.PATCH]
  ./deploy/converge.sh --rollback [--yes]
  ./deploy/converge.sh --check
  ./deploy/converge.sh --help

Options:
  --yes        Skip the confirmation prompt (scripts and cron do this).
  --force      Re-apply all stacks even when the tag is already deployed.
  --plan       Show the target, changed stacks, and status without changing anything.
  --rollback   Return to the previous release recorded in the state file.
  --no-crontab With apply, update the wrapper and LKG poller but not the crontab.
  --check      Validate repository paths and required files only.
  --help       Show this help.

Apply order:
  Portainer -> Meal_Project -> Home Assistant -> Traefik -> health -> cron

Infrastructure release tags use MAJOR.MINOR.PATCH without a "v" prefix.
USAGE
}

config_value() {
    local key="$1" default="$2" value=""

    if [[ -f "${REPO_ROOT}/deploy/deploy.conf" ]]; then
        value="$(sed -n "s/^${key}=//p" "${REPO_ROOT}/deploy/deploy.conf" | tail -n 1)"
    fi

    if [[ -z "${value}" ]]; then
        printf '%s' "${default}"
    else
        printf '%s' "${value}"
    fi
}

notify() {
    local status="$1" subject="$2" message="$3"

    [[ "$(config_value notify 1)" == "1" ]] || return 0
    [[ -x "${NOTIFY_SCRIPT}" ]] || return 0

    "${NOTIFY_SCRIPT}" "${status}" "${subject}" "${message}" \
        || warn "Could not send notification: ${subject}"
}

read_state_value() {
    local path="$1" key="$2" value=""

    [[ -f "${path}" ]] || return 0
    value="$(sed -n "s/^${key}=//p" "${path}" | tail -n 1)"
    printf '%s' "${value}"
}

write_state() {
    local deployed_tag="$1" deployed_commit="$2"
    local previous_tag="$3" previous_commit="$4"
    local last_result="$5" failed_tag="$6"
    local failed_at="" temp

    mkdir -p -- "${STATE_DIR}"
    chmod 700 "${STATE_DIR}"

    if [[ -n "${failed_tag}" ]]; then
        failed_at="$(date -u '+%Y-%m-%dT%H:%M:%SZ')"
    fi

    temp="$(mktemp "${STATE_DIR}/.infra_deploy.XXXXXX")"
    chmod 600 "${temp}"

    cat > "${temp}" <<EOF
STATE_VERSION=1
DEPLOYED_TAG=${deployed_tag}
DEPLOYED_COMMIT=${deployed_commit}
PREVIOUS_TAG=${previous_tag}
PREVIOUS_COMMIT=${previous_commit}
LAST_RESULT=${last_result}
FAILED_TAG=${failed_tag}
FAILED_AT=${failed_at}
DEPLOYED_AT=$(date -u '+%Y-%m-%dT%H:%M:%SZ')
EOF

    mv -f -- "${temp}" "${STATE_FILE}"
    chmod 600 "${STATE_FILE}"
}

confirm() {
    local prompt="$1" answer

    [[ "${ASSUME_YES}" == "1" ]] && return 0
    [[ -t 0 ]] || return 0

    read -r -p "${prompt} [y/N] " answer
    [[ "${answer}" =~ ^[Yy]([Ee][Ss])?$ ]]
}

tracked_tree_dirty() {
    [[ -n "$(git -C "${REPO_ROOT}" status --porcelain --untracked-files=no)" ]]
}

require_clean_tree() {
    local dirty

    # Untracked runtime files (logs, local overrides) are expected on the host.
    # The release checkout refuses to proceed if one would be overwritten.
    dirty="$(git -C "${REPO_ROOT}" status --porcelain --untracked-files=no)"
    if [[ -n "${dirty}" ]]; then
        printf '%s\n' "${dirty}" >&2
        die "The tracked working tree is not clean. Commit, stash, or restore tracked changes before converging."
    fi
}

fetch_remote() {
    log "Fetching tags and main from origin."
    git -C "${REPO_ROOT}" fetch --tags --prune origin \
        '+refs/heads/main:refs/remotes/origin/main' >/dev/null 2>&1 \
        || die "Could not fetch origin. Check network access and the repository remote."
}

resolve_tag_commit() {
    local tag="$1" commit=""

    if ! git -C "${REPO_ROOT}" rev-parse --verify --quiet "refs/tags/${tag}" >/dev/null; then
        fetch_remote
    fi

    commit="$(git -C "${REPO_ROOT}" rev-parse --verify --quiet "refs/tags/${tag}^{commit}" || true)"
    [[ -n "${commit}" ]] || die "Release tag not found: ${tag}"
    printf '%s' "${commit}"
}

ensure_reachable_from_main() {
    local commit="$1" tag="$2"

    git -C "${REPO_ROOT}" merge-base --is-ancestor "${commit}" "refs/remotes/origin/main" \
        || die "Tag ${tag} (${commit}) is not reachable from origin/main."
}

latest_local_tag() {
    git -C "${REPO_ROOT}" tag --list \
        | grep -E "${TAG_PATTERN}" \
        | sort -V \
        | tail -n 1 \
        || true
}

tag_for_commit() {
    local commit="$1" tag=""

    tag="$(git -C "${REPO_ROOT}" describe --tags --exact-match "${commit}" 2>/dev/null || true)"
    if [[ "${tag}" =~ ${TAG_PATTERN} ]]; then
        printf '%s' "${tag}"
    fi
}

compute_changed_stacks() {
    local from_commit="$1" to_commit="$2" path

    STACK_CHANGED=(
        [portainer]=0
        [meal]=0
        [homeassistant]=0
        [traefik]=0
    )

    if [[ -z "${from_commit}" ]]; then
        STACK_CHANGED[portainer]=1
        STACK_CHANGED[meal]=1
        STACK_CHANGED[homeassistant]=1
        STACK_CHANGED[traefik]=1
        return 0
    fi

    if [[ "${from_commit}" == "${to_commit}" ]]; then
        if [[ "${FORCE}" == "1" ]]; then
            STACK_CHANGED[portainer]=1
            STACK_CHANGED[meal]=1
            STACK_CHANGED[homeassistant]=1
            STACK_CHANGED[traefik]=1
        fi
        return 0
    fi

    while IFS= read -r path; do
        case "${path}" in
            *.md)                         continue ;;
            portainer/*)                  STACK_CHANGED[portainer]=1 ;;
            meal_project/*)               STACK_CHANGED[meal]=1 ;;
            homeassistant/*)              STACK_CHANGED[homeassistant]=1 ;;
            traefik/*)                    STACK_CHANGED[traefik]=1 ;;
        esac
    done < <(git -C "${REPO_ROOT}" diff --name-only "${from_commit}" "${to_commit}")
}

has_changed_stacks() {
    local stack
    for stack in portainer meal homeassistant traefik; do
        [[ "${STACK_CHANGED[${stack}]}" == "1" ]] && return 0
    done
    return 1
}

apply_portainer() {
    [[ "${STACK_CHANGED[portainer]}" == "1" ]] || return 0
    log "Applying Portainer configuration."
    "${PORTAINER_DEPLOY}" --reconcile --yes
    STACKS_APPLIED=$((STACKS_APPLIED + 1))
}

apply_meal() {
    local tag

    [[ "${STACK_CHANGED[meal]}" == "1" ]] || return 0

    tag="$(read_state_value "${MEAL_STATE_FILE}" CURRENT_TAG)"
    [[ -n "${tag}" ]] \
        || die "meal_project/ changed, but ${MEAL_STATE_FILE} has no CURRENT_TAG. Deploy Meal_Project once manually first."

    log "Reconciling Meal_Project ${tag} from the current configuration."
    "${MEAL_DEPLOY}" "${tag}" --yes
    STACKS_APPLIED=$((STACKS_APPLIED + 1))
}

apply_homeassistant() {
    [[ "${STACK_CHANGED[homeassistant]}" == "1" ]] || return 0
    log "Applying Home Assistant configuration."
    "${HA_DEPLOY}" reconcile
    STACKS_APPLIED=$((STACKS_APPLIED + 1))
}

apply_traefik() {
    [[ "${STACK_CHANGED[traefik]}" == "1" ]] || return 0
    log "Applying Traefik configuration."
    "${TRAEFIK_DEPLOY}" --reconcile --yes
    STACKS_APPLIED=$((STACKS_APPLIED + 1))
}

apply_stacks_forward() {
    apply_portainer
    apply_meal
    apply_homeassistant
    apply_traefik
}

apply_stacks_reverse() {
    local failures=0

    apply_traefik || failures=1
    apply_homeassistant || failures=1
    apply_meal || failures=1
    apply_portainer || failures=1

    return "${failures}"
}

run_health() {
    local attempts="${1:-${HEALTH_ATTEMPTS}}" attempt

    for ((attempt = 1; attempt <= attempts; attempt++)); do
        log "Health check attempt ${attempt}/${attempts}."
        if "${HEALTH_SCRIPT}"; then
            log "Health checks passed."
            return 0
        fi
        if (( attempt < attempts )); then
            sleep "${HEALTH_DELAY}"
        fi
    done

    warn "Health checks did not pass after ${attempts} attempt(s)."
    return 1
}

install_automation() {
    log "Installing the release deploy wrapper and last-known-good poller."
    if [[ "${INSTALL_CRONTAB}" == "1" ]]; then
        "${INSTALL_SCRIPT}" --crontab
    else
        "${INSTALL_SCRIPT}"
    fi
}

check() {
    local failures=0 path

    log "Infrastructure converge preflight"
    log "Repository: ${REPO_ROOT}"

    for path in \
        "${PORTAINER_DEPLOY}" \
        "${MEAL_DEPLOY}" \
        "${HA_DEPLOY}" \
        "${TRAEFIK_DEPLOY}" \
        "${INSTALL_SCRIPT}" \
        "${HEALTH_SCRIPT}" \
        "${NOTIFY_SCRIPT}" \
        "${CRONTAB_FILE}" \
        "${SANITY_SCRIPT}"
    do
        if [[ -f "${path}" ]]; then
            printf '  ok   %s\n' "${path}"
        else
            printf '  FAIL %s\n' "${path}" >&2
            failures=$((failures + 1))
        fi
    done

    for path in "${PORTAINER_DEPLOY}" "${MEAL_DEPLOY}" "${HA_DEPLOY}" "${TRAEFIK_DEPLOY}" "${HEALTH_SCRIPT}"; do
        if [[ -x "${path}" ]]; then
            printf '  ok   executable: %s\n' "${path}"
        else
            printf '  FAIL not executable: %s\n' "${path}" >&2
            failures=$((failures + 1))
        fi
    done

    if git -C "${REPO_ROOT}" rev-parse --is-inside-work-tree >/dev/null 2>&1; then
        printf '  ok   git working tree\n'
    else
        printf '  FAIL %s\n' "not inside a git working tree" >&2
        failures=$((failures + 1))
    fi

    if tracked_tree_dirty; then
        printf '  note tracked working tree has uncommitted changes; apply will refuse to run\n'
    else
        printf '  ok   tracked working tree is clean\n'
    fi

    if mkdir -p -- "${STATE_DIR}" 2>/dev/null \
        && touch "${STATE_DIR}/.converge-write-test" 2>/dev/null; then
        rm -f -- "${STATE_DIR}/.converge-write-test"
        printf '  ok   state directory is writable: %s\n' "${STATE_DIR}"
    else
        printf '  FAIL state directory is not writable: %s\n' "${STATE_DIR}" >&2
        failures=$((failures + 1))
    fi

    for command in git docker flock curl python3; do
        if command -v "${command}" >/dev/null 2>&1; then
            printf '  ok   %s\n' "${command}"
        else
            printf '  note %s is not installed (required on the M2)\n' "${command}"
        fi
    done

    printf '\n'
    if (( failures > 0 )); then
        printf 'Converge preflight failed: %s problem(s).\n' "${failures}" >&2
        return 1
    fi

    printf 'Converge preflight passed.\n'
    return 0
}

print_plan() {
    local requested_tag="$1" current_tag current_commit failed recorded_commit

    current_commit="$(git -C "${REPO_ROOT}" rev-parse HEAD)"
    current_tag="$(tag_for_commit "${current_commit}")"
    PREVIOUS_TAG="$(read_state_value "${STATE_FILE}" DEPLOYED_TAG)"
    recorded_commit="$(read_state_value "${STATE_FILE}" DEPLOYED_COMMIT)"
    failed="$(read_state_value "${STATE_FILE}" FAILED_TAG)"

    if [[ -z "${requested_tag}" ]]; then
        requested_tag="$(latest_local_tag)"
    fi

    printf 'Infrastructure converge plan\n'
    printf '  repository: %s\n' "${REPO_ROOT}"
    printf '  checkout:   %s (%s)\n' "${current_tag:-detached}" "${current_commit:0:12}"
    printf '  state:      deployed=%s previous=%s failed=%s\n' \
        "${PREVIOUS_TAG:-unknown}" \
        "$(read_state_value "${STATE_FILE}" PREVIOUS_TAG)" \
        "${failed:-none}"
    printf '\n'

    if [[ -z "${requested_tag}" ]]; then
        printf '  target:     no matching release tags found\n'
        printf '  status:     UNKNOWN\n'
        return 0
    fi

    printf '  target:     %s\n' "${requested_tag}"

    if ! TARGET_COMMIT="$(git -C "${REPO_ROOT}" rev-parse --verify --quiet "refs/tags/${requested_tag}^{commit}" 2>/dev/null)"; then
        TARGET_COMMIT=""
    fi
    if [[ -z "${TARGET_COMMIT}" ]]; then
        printf '  commit:     tag not fetched (run without --plan to fetch)\n'
    else
        printf '  commit:     %s\n' "${TARGET_COMMIT:0:12}"
    fi

    compute_changed_stacks "${current_commit}" "${TARGET_COMMIT:-${current_commit}}"

    printf '  changed:'
    if has_changed_stacks; then
        [[ "${STACK_CHANGED[portainer]}" == "1" ]] && printf ' portainer'
        [[ "${STACK_CHANGED[meal]}" == "1" ]] && printf ' meal'
        [[ "${STACK_CHANGED[homeassistant]}" == "1" ]] && printf ' homeassistant'
        [[ "${STACK_CHANGED[traefik]}" == "1" ]] && printf ' traefik'
    else
        printf ' none'
    fi
    printf '\n'

    if [[ "${failed}" == "${requested_tag}" ]]; then
        printf '  status:     BLOCKED (clear with ./deploy/poll.sh --clear-block infra)\n'
    elif tracked_tree_dirty; then
        printf '  status:     DIRTY (tracked changes; apply will refuse to run)\n'
    elif [[ -n "${TARGET_COMMIT}" \
        && "${TARGET_COMMIT}" == "${current_commit}" \
        && "${recorded_commit}" == "${TARGET_COMMIT}" \
        && "${FORCE}" != "1" ]]; then
        printf '  status:     UP TO DATE\n'
    else
        printf '  status:     READY\n'
    fi
}

rollback_and_block() {
    local original_code="$1" rollback_ok=0 health_ok=0

    set +e
    ROLLBACK_DONE=1
    APPLY_ACTIVE=0

    warn "Converge of ${TARGET_TAG} failed; starting automatic rollback."
    warn "Failed tag is blocked; automatic retries will not loop."

    if [[ -z "${PREVIOUS_COMMIT}" ]]; then
        warn "No previous commit is recorded. Automatic rollback is not possible."
    elif ! git -C "${REPO_ROOT}" checkout --detach "${PREVIOUS_COMMIT}" >/dev/null 2>&1; then
        warn "Could not check out the previous commit ${PREVIOUS_COMMIT}."
    else
        rollback_ok=1
        if (( STACKS_APPLIED > 0 )); then
            log "Re-applying changed stacks from ${PREVIOUS_TAG:-the previous commit}."
            if ! apply_stacks_reverse; then
                rollback_ok=0
            fi
        fi
        if run_health "${HEALTH_ATTEMPTS}"; then
            health_ok=1
        fi
    fi

    if (( rollback_ok == 1 && health_ok == 1 )); then
        write_state \
            "${PREVIOUS_TAG}" \
            "${PREVIOUS_COMMIT}" \
            "${OLD_PREVIOUS_TAG}" \
            "${OLD_PREVIOUS_COMMIT}" \
            "rollback" \
            "${TARGET_TAG}"
        rm -f -- "${PAUSE_FILE}"
        log "Rollback to ${PREVIOUS_TAG:-${PREVIOUS_COMMIT}} verified; ${TARGET_TAG} is blocked."
        notify \
            "failure" \
            "Infrastructure ${TARGET_TAG} failed and was rolled back" \
            "Infrastructure converge FAILED on $(hostname).
Previous release: ${PREVIOUS_TAG:-${PREVIOUS_COMMIT}}
Attempted release: ${TARGET_TAG}
Result: rolled back and health checks passed.

The failed tag is blocked from automatic retries. After fixing the release:
  ./deploy/poll.sh --clear-block infra

Logs: ${LOG_FILE}"
    else
        write_state \
            "" \
            "" \
            "${PREVIOUS_TAG}" \
            "${PREVIOUS_COMMIT}" \
            "rollback-failed" \
            "${TARGET_TAG}"
        mkdir -p -- "${STATE_DIR}"
        touch "${PAUSE_FILE}"
        log "ERROR: Rollback could not be verified. Automatic deploys are paused."
        notify \
            "failure" \
            "Infrastructure ${TARGET_TAG} rollback FAILED - manual recovery required" \
            "Infrastructure converge FAILED and rollback could not be verified on $(hostname).
Previous release: ${PREVIOUS_TAG:-${PREVIOUS_COMMIT}}
Attempted release: ${TARGET_TAG}

Automatic deploys have been paused with ${PAUSE_FILE}.
Manual recovery is required before resuming.

Logs: ${LOG_FILE}"
    fi

    set -e
    exit "${original_code}"
}

on_exit() {
    local code=$?

    trap - EXIT

    # Never remove anything that is not our own temp snapshot, even if a child
    # process inherited the snapshot marker.
    if [[ -n "${SNAPSHOT_FILE}" && "${SNAPSHOT_FILE}" == "${STATE_DIR}"/.converge.* ]]; then
        rm -f -- "${SNAPSHOT_FILE}"
    fi

    if (( code != 0 )) && (( APPLY_ACTIVE == 1 )) && (( ROLLBACK_DONE == 0 )); then
        if (( AUTO_ROLLBACK == 1 )); then
            rollback_and_block "${code}"
        else
            mkdir -p -- "${STATE_DIR}"
            touch "${PAUSE_FILE}"
            warn "Manual rollback did not complete. Automatic deploys are paused."
            notify \
                "failure" \
                "Infrastructure rollback FAILED - manual recovery required" \
                "Infrastructure rollback did not complete on $(hostname).
Target: ${TARGET_TAG}
Checkout: ${PREVIOUS_COMMIT:-unknown}

Automatic deploys have been paused with ${PAUSE_FILE}.
Manual recovery is required before resuming.

Logs: ${LOG_FILE}"
        fi
    fi

    exit "${code}"
}

acquire_lock() {
    mkdir -p -- "${STATE_DIR}"
    chmod 700 "${STATE_DIR}"

    if [[ "${HOMELAB_DEPLOY_LOCK_HELD:-0}" == "1" ]]; then
        log "Using the release deploy lock already held by the poller."
        return 0
    fi

    command -v flock >/dev/null 2>&1 \
        || die "flock is required for release deploys but was not found."

    exec 9>"${LOCK_FILE}"
    flock -n 9 || die "Another release deploy is already running."
}

run_apply() {
    local requested_tag="$1" current_commit recorded_commit

    require_clean_tree
    fetch_remote

    TARGET_COMMIT="$(resolve_tag_commit "${requested_tag}")"
    ensure_reachable_from_main "${TARGET_COMMIT}" "${requested_tag}"

    current_commit="$(git -C "${REPO_ROOT}" rev-parse HEAD)"
    recorded_commit="$(read_state_value "${STATE_FILE}" DEPLOYED_COMMIT)"
    PREVIOUS_TAG="$(read_state_value "${STATE_FILE}" DEPLOYED_TAG)"
    PREVIOUS_COMMIT="${recorded_commit}"

    # Roll back to what was actually deployed when the state file records it;
    # otherwise fall back to the current checkout.
    if [[ -z "${PREVIOUS_COMMIT}" ]]; then
        PREVIOUS_COMMIT="${current_commit}"
    fi
    if [[ -z "${PREVIOUS_TAG}" ]]; then
        PREVIOUS_TAG="$(tag_for_commit "${PREVIOUS_COMMIT}")"
    fi

    OLD_PREVIOUS_TAG="$(read_state_value "${STATE_FILE}" PREVIOUS_TAG)"
    OLD_PREVIOUS_COMMIT="$(read_state_value "${STATE_FILE}" PREVIOUS_COMMIT)"
    EXISTING_FAILED_TAG="$(read_state_value "${STATE_FILE}" FAILED_TAG)"

    compute_changed_stacks "${current_commit}" "${TARGET_COMMIT}"

    printf '\n'
    printf 'Infrastructure converge\n'
    printf '  target:   %s (%s)\n' "${requested_tag}" "${TARGET_COMMIT:0:12}"
    printf '  previous: %s (%s)\n' "${PREVIOUS_TAG:-unknown}" "${PREVIOUS_COMMIT:0:12}"
    printf '  changed:  '
    if has_changed_stacks; then
        [[ "${STACK_CHANGED[portainer]}" == "1" ]] && printf 'portainer '
        [[ "${STACK_CHANGED[meal]}" == "1" ]] && printf 'meal '
        [[ "${STACK_CHANGED[homeassistant]}" == "1" ]] && printf 'homeassistant '
        [[ "${STACK_CHANGED[traefik]}" == "1" ]] && printf 'traefik '
    else
        printf 'none'
    fi
    printf '\n\n'

    if [[ -n "${recorded_commit}" ]] \
        && [[ "${TARGET_COMMIT}" == "${current_commit}" ]] \
        && [[ "${recorded_commit}" == "${TARGET_COMMIT}" ]] \
        && [[ "${EXISTING_FAILED_TAG}" != "${requested_tag}" ]] \
        && [[ "${FORCE}" != "1" ]]; then
        log "Checkout is already at ${requested_tag} and it is recorded as deployed; nothing to apply."
        write_state \
            "${requested_tag}" \
            "${TARGET_COMMIT}" \
            "${OLD_PREVIOUS_TAG}" \
            "${OLD_PREVIOUS_COMMIT}" \
            "up-to-date" \
            "${EXISTING_FAILED_TAG}"
        return 0
    fi

    if [[ "${EXISTING_FAILED_TAG}" == "${requested_tag}" && "${FORCE}" != "1" ]]; then
        die "${requested_tag} is blocked from a previous failure. Clear it with ./deploy/poll.sh --clear-block infra, or use --force after fixing the release."
    fi

    if ! confirm "Converge the host to infrastructure ${requested_tag}?"; then
        log "Converge cancelled."
        return 0
    fi

    log "Moving the production checkout to ${requested_tag}."
    git -C "${REPO_ROOT}" -c advice.detachedHead=false checkout --detach "${TARGET_COMMIT}"
    APPLY_ACTIVE=1

    log "Validating the release checkout."
    "${SANITY_SCRIPT}" --host

    log "Applying changed stacks."
    apply_stacks_forward

    if ! run_health "${HEALTH_ATTEMPTS}"; then
        die "Host health check failed after applying ${requested_tag}."
    fi

    install_automation

    write_state \
        "${requested_tag}" \
        "${TARGET_COMMIT}" \
        "${PREVIOUS_TAG}" \
        "${PREVIOUS_COMMIT}" \
        "success" \
        ""
    APPLY_ACTIVE=0

    log "Infrastructure converge to ${requested_tag} completed successfully."
    log "Production checkout is detached at ${TARGET_COMMIT}. Return to main with: git -C ${REPO_ROOT} switch main"
    notify \
        "success" \
        "Infrastructure ${requested_tag} deployed" \
        "Infrastructure converge succeeded on $(hostname).
Previous release: ${PREVIOUS_TAG:-unknown}
Deployed release: ${requested_tag}
Commit: ${TARGET_COMMIT}

Logs: ${LOG_FILE}"
}

run_rollback() {
    local current_commit

    AUTO_ROLLBACK=0

    require_clean_tree
    fetch_remote

    PREVIOUS_TAG="$(read_state_value "${STATE_FILE}" PREVIOUS_TAG)"
    PREVIOUS_COMMIT="$(read_state_value "${STATE_FILE}" PREVIOUS_COMMIT)"
    EXISTING_FAILED_TAG="$(read_state_value "${STATE_FILE}" FAILED_TAG)"

    [[ -n "${PREVIOUS_TAG}" && -n "${PREVIOUS_COMMIT}" ]] \
        || die "No previous release is recorded in ${STATE_FILE}; cannot roll back automatically."

    TARGET_TAG="${PREVIOUS_TAG}"
    TARGET_COMMIT="$(git -C "${REPO_ROOT}" rev-parse --verify --quiet "${PREVIOUS_COMMIT}^{commit}" || true)"
    [[ -n "${TARGET_COMMIT}" ]] \
        || die "Previous commit ${PREVIOUS_COMMIT} is not available locally."

    current_commit="$(git -C "${REPO_ROOT}" rev-parse HEAD)"
    compute_changed_stacks "${current_commit}" "${TARGET_COMMIT}"

    printf '\n'
    printf 'Infrastructure rollback\n'
    printf '  current:  %s\n' "${current_commit:0:12}"
    printf '  target:   %s (%s)\n' "${TARGET_TAG}" "${TARGET_COMMIT:0:12}"
    printf '\n'

    if [[ "${current_commit}" == "${TARGET_COMMIT}" ]]; then
        log "Checkout is already at ${TARGET_TAG}; nothing to roll back."
        return 0
    fi

    if ! confirm "Roll the host back to infrastructure ${TARGET_TAG}?"; then
        log "Rollback cancelled."
        return 0
    fi

    PREVIOUS_COMMIT="${current_commit}"
    PREVIOUS_TAG="$(tag_for_commit "${current_commit}")"

    log "Moving the production checkout to ${TARGET_TAG}."
    git -C "${REPO_ROOT}" -c advice.detachedHead=false checkout --detach "${TARGET_COMMIT}"
    APPLY_ACTIVE=1

    log "Validating the rollback checkout."
    "${SANITY_SCRIPT}" --host

    apply_stacks_forward

    if ! run_health "${HEALTH_ATTEMPTS}"; then
        die "Host health check failed after rolling back to ${TARGET_TAG}."
    fi

    install_automation

    write_state \
        "${TARGET_TAG}" \
        "${TARGET_COMMIT}" \
        "${PREVIOUS_TAG}" \
        "${PREVIOUS_COMMIT}" \
        "rollback" \
        "${EXISTING_FAILED_TAG}"
    APPLY_ACTIVE=0

    log "Infrastructure rollback to ${TARGET_TAG} completed successfully."
}

main() {
    local arg

    for arg in "$@"; do
        case "${arg}" in
            --help|-h) usage; return 0 ;;
            --check)    ACTION="check" ;;
            --plan)     ACTION="plan" ;;
            --rollback) ACTION="rollback" ;;
            --apply)    ACTION="apply" ;;
            --yes)      ASSUME_YES=1 ;;
            --force)    FORCE=1 ;;
            --no-crontab) INSTALL_CRONTAB=0 ;;
            --*)        die "Unknown option: ${arg}. Run --help for usage." ;;
            *)
                [[ -z "${TARGET_TAG}" ]] || die "Only one release tag may be provided."
                TARGET_TAG="${arg}"
                ;;
        esac
    done

    case "${ACTION}" in
        apply|rollback) snapshot_and_reexec "$@" ;;
    esac

    trap on_exit EXIT
    # A terminated apply still needs its EXIT trap to restore the previous
    # release. The poller sends SIGTERM to the process group on timeout.
    trap 'exit 130' INT
    trap 'exit 143' TERM

    case "${ACTION}" in
        check)
            [[ -z "${TARGET_TAG}" ]] || die "--check does not accept a release tag."
            check
            ;;
        plan)
            print_plan "${TARGET_TAG}"
            ;;
        rollback)
            [[ -z "${TARGET_TAG}" ]] || die "--rollback does not accept a release tag."
            acquire_lock
            run_rollback
            ;;
        apply)
            [[ -n "${TARGET_TAG}" ]] || die "A release tag is required. Example: ./deploy/converge.sh 1.2.3 --yes"
            [[ "${TARGET_TAG}" =~ ${TAG_PATTERN} ]] \
                || die "Invalid release tag: ${TARGET_TAG}. Expected MAJOR.MINOR.PATCH without a v prefix."
            acquire_lock
            run_apply "${TARGET_TAG}"
            ;;
    esac
}

main "$@"
