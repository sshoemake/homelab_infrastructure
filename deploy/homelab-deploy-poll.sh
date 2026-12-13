#!/usr/bin/env bash
#
# Stable cron entry point for release-driven deploys.
#
# The tracked copy lives in the repository. deploy/install.sh installs it to
# ~/.local/bin/homelab-deploy-poll so a converge that breaks the repository
# poller cannot also break the cron entry point.
#
# Resolution order:
#   1. The poller in the current production checkout, when it parses.
#   2. The last-known-good poller under ~/.local/share/homelab/deploy.
#
# Set HOMELAB_REPO_ROOT to override the production checkout location.

set -Eeuo pipefail

export PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin:${PATH:-}"
umask 077

readonly REPO_ROOT="${HOMELAB_REPO_ROOT:-${HOME}/homelab_infrastructure}"
readonly LKG_DIR="${XDG_DATA_HOME:-${HOME}/.local/share}/homelab/deploy"

PREFLIGHT_ERROR=""

valid_python() {
    local path="$1"
    [[ -f "${path}" ]] || return 1
    python3 -c 'import ast, sys; ast.parse(open(sys.argv[1], encoding="utf-8").read())' \
        "${path}" >/dev/null 2>&1
}

poller_usable() {
    local root="$1" output

    [[ -x "${root}/deploy/poll.sh" ]] || return 1
    valid_python "${root}/deploy/poll.py" || return 1

    # A release can pass a syntax check and still fail at import time or fail
    # its own preflight. Run the cheap read-only check before trusting it.
    if ! output="$(HOMELAB_REPO_ROOT="${root}" "${root}/deploy/poll.sh" --check 2>&1)"; then
        PREFLIGHT_ERROR="${output}"
        return 1
    fi
}

if poller_usable "${REPO_ROOT}"; then
    export HOMELAB_REPO_ROOT="${REPO_ROOT}"
    exec "${REPO_ROOT}/deploy/poll.sh" "$@"
fi

if [[ -x "${LKG_DIR}/poll.sh" ]] && valid_python "${LKG_DIR}/poll.py"; then
    printf '[%s] WARNING: %s/deploy/poll.sh failed its preflight; using %s\n' \
        "$(date '+%Y-%m-%d %H:%M:%S')" "${REPO_ROOT}" "${LKG_DIR}" >&2
    if [[ -n "${PREFLIGHT_ERROR}" ]]; then
        printf '%s\n' "${PREFLIGHT_ERROR}" | sed 's/^/    /' >&2
    fi
    export HOMELAB_REPO_ROOT="${REPO_ROOT}"
    exec "${LKG_DIR}/poll.sh" "$@"
fi

printf '[%s] ERROR: no runnable release deploy poller found under %s or %s\n' \
    "$(date '+%Y-%m-%d %H:%M:%S')" "${REPO_ROOT}/deploy" "${LKG_DIR}" >&2
exit 1
