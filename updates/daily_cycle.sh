#!/usr/bin/env bash
#
# Daily monitoring and automatic-update cycle.
#
# Runs the read-only daily report first, then the eligible-update orchestrator.
# The report remains independently runnable; this wrapper is what cron calls.
#

set -Eeuo pipefail
IFS=$'\n\t'

readonly SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
readonly DAILY_REPORT="${SCRIPT_DIR}/daily_report.sh"
readonly AUTO_UPDATE="${SCRIPT_DIR}/../auto-update/auto-update.sh"

readonly LOG_DIR="${HOME}/.local/state/homelab"
readonly LOG_FILE="${LOG_DIR}/daily_cycle.log"

log() {
    local line
    line="[$(date '+%Y-%m-%d %H:%M:%S')] $*"
    printf '%s\n' "${line}"
    printf '%s\n' "${line}" >> "${LOG_FILE}"
}

umask 077
mkdir -p -- "${LOG_DIR}"

for file in "${DAILY_REPORT}" "${AUTO_UPDATE}"; do
    if [[ ! -x "${file}" ]]; then
        log "ERROR: Required script is missing or not executable: ${file}"
        exit 1
    fi
done

log "Starting daily monitoring and update cycle."

REPORT_RC=0
"${DAILY_REPORT}" || REPORT_RC=$?
log "Daily report exit code: ${REPORT_RC}"

UPDATE_RC=0
"${AUTO_UPDATE}" --apply || UPDATE_RC=$?
log "Auto-update exit code: ${UPDATE_RC}"

# Preserve failures for the cron log. Monitoring problems should not hide an
# update failure, so the updater's status takes precedence.
if [[ "${UPDATE_RC}" -ne 0 ]]; then
    log "Daily cycle finished with update failures."
    exit "${UPDATE_RC}"
fi

if [[ "${REPORT_RC}" -ne 0 ]]; then
    log "Daily cycle finished with monitoring problems."
    exit "${REPORT_RC}"
fi

log "Daily cycle finished successfully."
exit 0
