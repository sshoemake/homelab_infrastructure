#!/usr/bin/env bash
#
# Install the stable release-deploy cron wrapper and last-known-good poller.
#
# Usage:
#   ./deploy/install.sh              Install the wrapper and refresh the LKG copy
#   ./deploy/install.sh --crontab    Also install cron/odroidm2.crontab
#   ./deploy/install.sh --force      Replace an existing wrapper
#   ./deploy/install.sh --check      Validate source files without installing
#   ./deploy/install.sh --help
#
# The tracked cron entry point is normally ~/.local/bin/homelab-deploy-poll.
# deploy/converge.sh runs this script after a successful converge so a release
# can update the poller and crontab without depending on the new poller to
# install itself.

set -Eeuo pipefail
IFS=$'\n\t'
umask 077

readonly SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
readonly REPO_ROOT="$(cd -- "${SCRIPT_DIR}/.." && pwd)"
readonly BIN_DIR="${HOME}/.local/bin"
readonly WRAPPER="${BIN_DIR}/homelab-deploy-poll"
readonly LKG_DIR="${XDG_DATA_HOME:-${HOME}/.local/share}/homelab/deploy"
readonly CRONTAB_FILE="${REPO_ROOT}/cron/odroidm2.crontab"

INSTALL_CRONTAB=0
CHECK_ONLY=0
FORCE=0

log()  { printf '[%s] %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*"; }
die()  { log "ERROR: $*" >&2; exit 1; }

usage() {
    cat <<'USAGE'
Usage:
  ./deploy/install.sh              Install the wrapper and refresh the LKG copy
  ./deploy/install.sh --crontab    Also install cron/odroidm2.crontab
  ./deploy/install.sh --force      Replace an existing wrapper
  ./deploy/install.sh --check      Validate source files without installing
  ./deploy/install.sh --help       Show this help

Installed paths:
  ~/.local/bin/homelab-deploy-poll
  ~/.local/share/homelab/deploy/poll.sh
  ~/.local/share/homelab/deploy/poll.py

The wrapper is only installed when it is missing or --force is given, so an
automatic converge cannot replace a working entry point with a broken copy.
USAGE
}

for arg in "$@"; do
    case "${arg}" in
        --crontab) INSTALL_CRONTAB=1 ;;
        --check)   CHECK_ONLY=1 ;;
        --force)   FORCE=1 ;;
        --help|-h) usage; exit 0 ;;
        *) die "Unknown option: ${arg}. Run --help for usage." ;;
    esac
done

check_sources() {
    local path failures=0

    for path in \
        "${SCRIPT_DIR}/homelab-deploy-poll.sh" \
        "${SCRIPT_DIR}/poll.sh" \
        "${SCRIPT_DIR}/poll.py" \
        "${CRONTAB_FILE}"
    do
        if [[ -f "${path}" ]]; then
            printf '  ok   %s\n' "${path}"
        else
            printf '  FAIL %s\n' "${path}" >&2
            failures=$((failures + 1))
        fi
    done

    if python3 -c 'import ast, sys; ast.parse(open(sys.argv[1], encoding="utf-8").read())' \
        "${SCRIPT_DIR}/poll.py" >/dev/null 2>&1; then
        printf '  ok   %s\n' "deploy/poll.py parses"
    else
        printf '  FAIL %s\n' "deploy/poll.py does not parse" >&2
        failures=$((failures + 1))
    fi

    for path in "${SCRIPT_DIR}/homelab-deploy-poll.sh" "${SCRIPT_DIR}/poll.sh"; do
        if bash -n "${path}" >/dev/null 2>&1; then
            printf '  ok   %s parses\n' "${path}"
        else
            printf '  FAIL %s does not parse\n' "${path}" >&2
            failures=$((failures + 1))
        fi
    done

    if [[ "${INSTALL_CRONTAB}" == "1" ]] && ! command -v crontab >/dev/null 2>&1; then
        printf '  FAIL %s\n' "crontab is not installed" >&2
        failures=$((failures + 1))
    fi

    if (( failures > 0 )); then
        printf 'Install preflight failed: %s problem(s).\n' "${failures}" >&2
        return 1
    fi

    printf 'Install preflight passed.\n'
    return 0
}

install_files() {
    if [[ -f "${WRAPPER}" && "${FORCE}" != "1" ]]; then
        log "Keeping existing ${WRAPPER} (use --force to replace it)"
    else
        log "Installing ${WRAPPER}"
        install -d -m 755 "${BIN_DIR}"
        install -m 755 "${SCRIPT_DIR}/homelab-deploy-poll.sh" "${WRAPPER}"
    fi

    log "Refreshing last-known-good poller in ${LKG_DIR}"
    install -d -m 700 "${LKG_DIR}"
    install -m 755 "${SCRIPT_DIR}/poll.sh" "${LKG_DIR}/poll.sh"
    install -m 644 "${SCRIPT_DIR}/poll.py" "${LKG_DIR}/poll.py"

    # Cron redirects output to this directory before the poller runs.
    install -d -m 700 "${HOME}/.local/state/homelab"

    if [[ "${INSTALL_CRONTAB}" == "1" ]]; then
        command -v crontab >/dev/null 2>&1 \
            || die "crontab is not installed; cannot install ${CRONTAB_FILE}"
        log "Installing crontab from ${CRONTAB_FILE}"
        crontab "${CRONTAB_FILE}"
        log "Installed crontab:"
        crontab -l | sed 's/^/    /'
    fi

    log "Poller entry point: ${WRAPPER}"
    log "Last-known-good:     ${LKG_DIR}"
}

if (( CHECK_ONLY == 1 )); then
    check_sources
    exit $?
fi

check_sources || die "install preflight failed"
install_files
