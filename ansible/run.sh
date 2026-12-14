#!/usr/bin/env bash
#
# Run the homelab OS update playbook.
#
# Usage:
#   ./run.sh check [ansible-playbook args...]
#   ./run.sh apply [ansible-playbook args...]
#
# Examples:
#   ./run.sh check
#   ./run.sh apply
#   ./run.sh check --limit odroidc5.local
#
# On the M2, the release poller and the container auto-updater already honour
# the ~/.local/state/homelab/deploy.lock file. Holding it exclusively here means
# neither can change the host while OS updates are running.
#
# Optional environment:
#   ANSIBLE_VENV               Controller venv (default: ~/.local/share/homelab/ansible/venv)
#   HOMELAB_STATE_DIR          State directory (default: ~/.local/state/homelab)
#   ANSIBLE_LOCK_WAIT_SECONDS  Lock wait in seconds (default: 900)
#   ANSIBLE_TIMEOUT_MINUTES    Overall timeout in minutes (default: 90)

set -Eeuo pipefail
IFS=$'\n\t'

readonly SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
readonly REPO_ROOT="$(cd -- "${SCRIPT_DIR}/.." && pwd)"
readonly PLAYBOOK="${SCRIPT_DIR}/update-os.yml"
readonly NOTIFY="${REPO_ROOT}/notifications/notify.sh"
readonly VENV="${ANSIBLE_VENV:-${HOME}/.local/share/homelab/ansible/venv}"
readonly ANSIBLE_PLAYBOOK="${VENV}/bin/ansible-playbook"
readonly STATE_DIR="${HOMELAB_STATE_DIR:-${HOME}/.local/state/homelab}"
readonly LOG_DIR="${STATE_DIR}/ansible"
readonly DEPLOY_LOCK="${STATE_DIR}/deploy.lock"
readonly PAUSE_FILE="${STATE_DIR}/deploy.pause"
readonly REBOOT_MARKER="${LOG_DIR}/reboot_pending"
readonly REBOOT_REQUIRED_MARKER="${LOG_DIR}/reboot_required"
readonly LOCK_WAIT_SECONDS="${ANSIBLE_LOCK_WAIT_SECONDS:-900}"
readonly TIMEOUT_MINUTES="${ANSIBLE_TIMEOUT_MINUTES:-90}"

log() {
    printf '[%s] %s\n' "$(date -u '+%Y-%m-%d %H:%M:%S UTC')" "$*" >&2
}

die() {
    log "ERROR: $*"
    exit 1
}

usage() {
    cat <<'USAGE'
Usage:
  ./run.sh check [ansible-playbook args...]
  ./run.sh apply [ansible-playbook args...]

  check   Run the playbook with --check --diff. Nothing is changed.
  apply   Apply OS updates and send a success/failure notification.

Examples:
  ./run.sh check
  ./run.sh apply
  ./run.sh check --limit odroidc5.local
USAGE
}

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

COMMAND="${1:-}"
case "${COMMAND}" in
    check|apply)
        shift
        ;;
    ""|-h|--help)
        usage
        exit 0
        ;;
    *)
        usage >&2
        exit 2
        ;;
esac

[[ -x "${ANSIBLE_PLAYBOOK}" ]] \
    || die "Ansible venv not found: ${ANSIBLE_PLAYBOOK}. Run ${SCRIPT_DIR}/setup.sh first."

[[ -x "${NOTIFY}" ]] \
    || die "Notification script is missing or not executable: ${NOTIFY}"

[[ "${LOCK_WAIT_SECONDS}" =~ ^[0-9]+$ ]] \
    || die "ANSIBLE_LOCK_WAIT_SECONDS must be a number."

[[ "${TIMEOUT_MINUTES}" =~ ^[0-9]+$ ]] \
    || die "ANSIBLE_TIMEOUT_MINUTES must be a number."

umask 077
mkdir -p -- "${LOG_DIR}"
find "${LOG_DIR}" -maxdepth 1 -type f -name '*.log' -mtime +120 -delete 2>/dev/null || true

LOG_FILE="${LOG_DIR}/$(date -u '+%Y%m%d_%H%M%S')_${COMMAND}.log"
readonly LOG_FILE

log "Starting ${COMMAND} run. Log: ${LOG_FILE}"

# Hold the same lock the release poller uses. auto-update takes a shared lock
# on this file, so an exclusive lock excludes both operations.
if command -v flock >/dev/null 2>&1; then
    exec 9>"${DEPLOY_LOCK}"
    if ! flock -x -w "${LOCK_WAIT_SECONDS}" 9; then
        log "ERROR: Could not acquire ${DEPLOY_LOCK} within ${LOCK_WAIT_SECONDS}s."
        notify failure \
            "OS updates skipped" \
            "Another release deploy or update was still running on $(hostname -s). No OS changes were applied."
        exit 1
    fi
else
    log "WARNING: flock is not available; running without the shared deploy lock."
fi

# A pending marker from an earlier run means the M2 was expected to reboot.
# If this run is starting, the marker is stale; clear it and the pause so a
# missed post-reboot check cannot block deploys forever. A check run leaves
# the markers and pause untouched.
if [[ "${COMMAND}" == "apply" ]]; then
    if [[ -f "${REBOOT_MARKER}" ]]; then
        log "Clearing a stale reboot marker and deploy pause from a previous run."
        rm -f -- "${REBOOT_MARKER}" "${PAUSE_FILE}"
    fi
    rm -f -- "${REBOOT_REQUIRED_MARKER}"
fi

ANSIBLE_ARGS=(
    "${PLAYBOOK}"
    -e "os_update_reboot_marker=${REBOOT_MARKER}"
)

if [[ "${COMMAND}" == "check" ]]; then
    ANSIBLE_ARGS+=(--check --diff)
fi

log "Running ${PLAYBOOK}."

run_playbook() {
    cd "${SCRIPT_DIR}" || exit 1
    ANSIBLE_CONFIG="${SCRIPT_DIR}/ansible.cfg" \
    ANSIBLE_FORCE_COLOR=0 \
        "${ANSIBLE_PLAYBOOK}" "${ANSIBLE_ARGS[@]}" "$@"
}

set +e
if command -v timeout >/dev/null 2>&1; then
    (
        cd "${SCRIPT_DIR}" || exit 1
        ANSIBLE_CONFIG="${SCRIPT_DIR}/ansible.cfg" \
        ANSIBLE_FORCE_COLOR=0 \
        timeout "$((TIMEOUT_MINUTES * 60))" \
            "${ANSIBLE_PLAYBOOK}" "${ANSIBLE_ARGS[@]}" "$@"
    ) 2>&1 | tee -a "${LOG_FILE}"
    RC=${PIPESTATUS[0]}
else
    log "WARNING: timeout is not available; running without an overall timeout."
    run_playbook "$@" 2>&1 | tee -a "${LOG_FILE}"
    RC=${PIPESTATUS[0]}
fi
set -e

if (( RC == 0 )); then
    log "Run completed successfully."

    if [[ "${COMMAND}" == "apply" ]]; then
        if [[ -f "${REBOOT_MARKER}" ]]; then
            touch "${PAUSE_FILE}"
            log "M2 reboot is scheduled; release deploys paused until post-reboot check."
            notify success \
                "Weekly OS updates completed" \
                "OS updates completed on the homelab fleet from $(hostname -s).

The M2 requires a reboot. A detached reboot is scheduled in about two minutes.
Release deploys are paused until ansible/post-reboot.sh verifies the host.

Log: ${LOG_FILE}"
        elif [[ -f "${REBOOT_REQUIRED_MARKER}" ]]; then
            log "The M2 requires a reboot, but automatic reboot is disabled."
            notify success \
                "Weekly OS updates completed; M2 reboot required" \
                "OS updates completed on the homelab fleet from $(hostname -s).

The M2 requires a reboot, but automatic reboot is disabled for this run.
Reboot the M2 manually when convenient, then confirm services with:
  ./updates/health.sh

Log: ${LOG_FILE}"
        else
            notify success \
                "Weekly OS updates completed" \
                "OS updates completed on the homelab fleet from $(hostname -s).

No reboot was required. Log: ${LOG_FILE}"
        fi
    fi

    exit 0
fi

if (( RC == 124 )); then
    log "ERROR: The run exceeded the ${TIMEOUT_MINUTES}-minute timeout."
    REASON="The run exceeded the ${TIMEOUT_MINUTES}-minute timeout."
else
    log "ERROR: The run failed with exit code ${RC}."
    REASON="The run failed with exit code ${RC}."
fi

if [[ "${COMMAND}" == "apply" ]]; then
    notify failure \
        "Weekly OS updates failed" \
        "OS updates failed on the homelab fleet from $(hostname -s).

${REASON}

Review the log:
${LOG_FILE}"
fi

exit "${RC}"
