#!/usr/bin/env bash
#
# Verify the M2 after a scheduled OS-update reboot.
#
# Installed as an @reboot cron entry. It does nothing unless update-os.yml
# left the reboot marker behind, so ordinary reboots stay quiet.
#
# On success it clears the marker and the deploy pause. On failure it keeps
# the pause so the release poller does not deploy onto a degraded host.

set -Eeuo pipefail
IFS=$'\n\t'

readonly SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
readonly REPO_ROOT="$(cd -- "${SCRIPT_DIR}/.." && pwd)"
readonly STATE_DIR="${HOMELAB_STATE_DIR:-${HOME}/.local/state/homelab}"
readonly LOG_DIR="${STATE_DIR}/ansible"
readonly MARKER="${LOG_DIR}/reboot_pending"
readonly PAUSE_FILE="${STATE_DIR}/deploy.pause"
readonly HEALTH="${REPO_ROOT}/updates/health.sh"
readonly NOTIFY="${REPO_ROOT}/notifications/notify.sh"

log() {
    printf '[%s] %s\n' "$(date -u '+%Y-%m-%d %H:%M:%S UTC')" "$*"
}

# Ordinary reboot: no scheduled OS update was pending.
[[ -f "${MARKER}" ]] || exit 0

umask 077
mkdir -p -- "${LOG_DIR}"

STAMP="$(date -u '+%Y%m%d_%H%M%S')"
readonly STAMP
readonly LOG_FILE="${LOG_DIR}/post_reboot_${STAMP}.log"
readonly HEALTH_LOG="${LOG_DIR}/post_reboot_health_${STAMP}.log"

exec >>"${LOG_FILE}" 2>&1

log "Post-reboot health check starting."

notify() {
    local status="$1"
    local subject="$2"
    local message="$3"

    if [[ -x "${NOTIFY}" ]]; then
        if ! "${NOTIFY}" "${status}" "${subject}" "${message}"; then
            log "WARNING: notification delivery failed."
        fi
    else
        log "WARNING: notification script is missing or not executable: ${NOTIFY}"
    fi
}

[[ -x "${HEALTH}" ]] || {
    log "ERROR: health check is missing or not executable: ${HEALTH}"
    notify failure \
        "M2 reboot health check failed" \
        "The health check script is missing on $(hostname -s). Release deploys remain paused.

Log: ${LOG_FILE}"
    exit 1
}

# Wait for Docker to accept commands before checking the services.
log "Waiting for Docker."
READY=0
for attempt in $(seq 1 60); do
    if docker info >/dev/null 2>&1; then
        READY=1
        break
    fi
    if (( attempt % 6 == 0 )); then
        log "Still waiting for Docker (${attempt}/60)."
    fi
    sleep 5
done

if (( READY == 0 )); then
    log "ERROR: Docker did not become ready within 5 minutes."
    rm -f -- "${MARKER}"
    notify failure \
        "M2 reboot health check failed" \
        "Docker did not become ready within 5 minutes on $(hostname -s).

Release deploys remain paused.
Log: ${LOG_FILE}"
    exit 1
fi

log "Docker is ready. Running service health checks."
RC=0
for attempt in 1 2 3; do
    if "${HEALTH}" >"${HEALTH_LOG}" 2>&1; then
        RC=0
        break
    else
        RC=$?
    fi
    log "Health check attempt ${attempt} returned ${RC}."
    if (( attempt < 3 )); then
        sleep 15
    fi
done

# The reboot happened, so the marker has served its purpose. Remove it either
# way to avoid re-running this check on every future boot.
rm -f -- "${MARKER}"

if (( RC == 0 )); then
    rm -f -- "${PAUSE_FILE}"
    log "Health checks passed; deploy pause cleared."
    notify success \
        "M2 reboot health check passed" \
        "The M2 returned after OS updates and all health checks passed on $(hostname -s).

Release deploys are active again.
Health report: ${HEALTH_LOG}
Log: ${LOG_FILE}"
    exit 0
fi

log "Health checks failed; deploy pause retained."
notify failure \
    "M2 reboot health check failed" \
    "The M2 returned after OS updates, but health checks failed on $(hostname -s).

Release deploys remain paused. Review the report, fix the service, then run:
  ./deploy/poll.sh --resume

Health report: ${HEALTH_LOG}
Log: ${LOG_FILE}

$(tail -n 15 "${HEALTH_LOG}" 2>/dev/null || true)"
exit "${RC}"
