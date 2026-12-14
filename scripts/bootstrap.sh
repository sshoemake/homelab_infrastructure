#!/usr/bin/env bash
#
# Bootstrap a clean Linux machine into this homelab infrastructure.
#
# Intended for a fresh machine: clone this repo, then run this script locally.
# It installs base packages, creates a local Ansible venv, and applies the
# selected bootstrap profile (default: portainer).
#
# Usage:
#   ./scripts/bootstrap.sh
#   ./scripts/bootstrap.sh --profile portainer
#   ./scripts/bootstrap.sh --check
#   ./scripts/bootstrap.sh --help
#
# Notes:
# - Supports Debian/Ubuntu (apt-based) hosts.
# - Requires sudo for system package and Docker installation.
# - Safe to re-run; local .env files are not overwritten.

set -Eeuo pipefail
IFS=$'\n\t'

readonly SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
readonly REPO_ROOT="$(cd -- "${SCRIPT_DIR}/.." && pwd)"
readonly VENV="${HOMELAB_BOOTSTRAP_VENV:-${HOME}/.local/share/homelab/bootstrap-venv}"
readonly PYTHON="${PYTHON:-python3}"
readonly PROFILE_DEFAULT="portainer"

PROFILE="${PROFILE_DEFAULT}"
CHECK_MODE=0

log() { printf '[bootstrap] %s\n' "$*"; }
die() { printf '[bootstrap] ERROR: %s\n' "$*" >&2; exit 1; }

usage() {
    cat <<'USAGE'
Usage:
  ./scripts/bootstrap.sh [--profile portainer] [--check]

Options:
  --profile NAME   Bootstrap profile to apply (default: portainer)
  --check          Run Ansible in check mode (no changes). Note: some tasks
                   (including the Portainer deploy command) are not check-safe.
  --help           Show this help

Examples:
  ./scripts/bootstrap.sh
  ./scripts/bootstrap.sh --profile portainer

What this does (portainer profile):
  - Installs base OS packages (apt) needed for Ansible/Docker/bootstrap
  - Creates a local Ansible virtual environment
  - Installs Docker Engine + Compose plugin
  - Creates portainer/compose/.env from .env.example if missing
  - Deploys Portainer using the repo's pinned compose config

Run this on the target machine after cloning the repo.
USAGE
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        --profile)
            [[ $# -ge 2 ]] || die "--profile requires a value"
            PROFILE="$2"
            shift 2
            ;;
        --check)
            CHECK_MODE=1
            shift
            ;;
        --help|-h)
            usage
            exit 0
            ;;
        *)
            die "Unknown option: $1 (run --help)"
            ;;
    esac
done

case "${PROFILE}" in
    portainer)
        PLAYBOOK="${REPO_ROOT}/ansible/bootstrap.yml"
        ;;
    *)
        die "Unknown profile: ${PROFILE}. Supported: portainer"
        ;;
esac

[[ -f "${PLAYBOOK}" ]] || die "Bootstrap playbook not found: ${PLAYBOOK}"

command -v "${PYTHON}" >/dev/null 2>&1 || die "python3 is required. Install it first: sudo apt update && sudo apt install -y python3 python3-venv"

if ! command -v sudo >/dev/null 2>&1; then
    die "sudo is required."
fi

log "Target repo: ${REPO_ROOT}"
log "Profile: ${PROFILE}"

if ! sudo -n true >/dev/null 2>&1; then
    log "Sudo access is required; you may be prompted for your password."
    sudo -v
fi

log "Installing minimal OS prerequisites (apt)..."
sudo apt-get update
sudo apt-get install -y python3 python3-venv python3-apt git curl ca-certificates

if [[ ! -x "${VENV}/bin/python" ]]; then
    log "Creating bootstrap venv: ${VENV}"
    mkdir -p -- "$(dirname -- "${VENV}")"
    "${PYTHON}" -m venv --system-site-packages "${VENV}" || die "Could not create venv. Ensure python3-venv is installed."
else
    log "Using existing bootstrap venv: ${VENV}"
fi

log "Installing Ansible in venv..."
"${VENV}/bin/python" -m pip install --upgrade pip >/dev/null
"${VENV}/bin/pip" install --upgrade ansible-core >/dev/null

export ANSIBLE_CONFIG="${REPO_ROOT}/ansible/ansible.cfg"
export ANSIBLE_LOCAL_TEMP="${HOME}/.ansible/tmp"
export ANSIBLE_REMOTE_TEMP="${HOME}/.ansible/tmp"
mkdir -p -- "${ANSIBLE_LOCAL_TEMP}"

ANSIBLE_ARGS=(
    -i "localhost,"
    --connection local
    "${PLAYBOOK}"
    -e "homelab_repo_root=${REPO_ROOT}"
    -e "homelab_user=${USER}"
)

if [[ "${CHECK_MODE}" == "1" ]]; then
    log "Running in --check mode (Ansible)."
    ANSIBLE_ARGS+=(--check)
fi

# Ask for become password only when not already passwordless.
if sudo -n true >/dev/null 2>&1; then
    ANSIBLE_ARGS+=(--become)
else
    ANSIBLE_ARGS+=(--become -K)
fi

log "Running Ansible bootstrap playbook..."
"${VENV}/bin/ansible-playbook" "${ANSIBLE_ARGS[@]}"

log "Done. If this was a fresh Docker install, log out/in so '${USER}' can run docker without sudo."
