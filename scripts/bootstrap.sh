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
readonly ALL_PROFILES="portainer,homeassistant,notifications"
readonly SUPPORTED_PROFILES="portainer homeassistant notifications cloudflare all"

CHECK_MODE=0
REQUESTED_PROFILES=()

log() { printf '[bootstrap] %s\n' "$*"; }
die() { printf '[bootstrap] ERROR: %s\n' "$*" >&2; exit 1; }

usage() {
    cat <<'USAGE'
Usage:
  ./scripts/bootstrap.sh [--profile <name>[,<name>...]] [--all] [--check]

Options:
  --profile NAME   Bootstrap profile to apply (default: portainer).
                   May be repeated or comma-separated.
                   Supported: portainer, homeassistant, notifications, cloudflare, all
  --all            Apply all supported clean-machine profiles (portainer,homeassistant)
  --list           List supported profiles and exit
  --check          Run Ansible in check mode (no changes). Note: some deploy
                   command tasks may not be check-safe.
  --help           Show this help

Examples:
  ./scripts/bootstrap.sh
  ./scripts/bootstrap.sh --profile portainer
  ./scripts/bootstrap.sh --profile homeassistant
  ./scripts/bootstrap.sh --profile portainer,homeassistant
  ./scripts/bootstrap.sh --all

Profiles:
  portainer      Docker + Portainer (repo-pinned compose deploy)
  homeassistant  Docker + Home Assistant (local compose deploy)
  notifications  msmtp email notifications (SMTP config from canonical config)
  cloudflare     Cloudflare DDNS (venv + .env; schedule separately via cron)
  all            portainer + homeassistant + notifications

What this does:
  - Installs base OS packages (apt) needed for Ansible/Docker/bootstrap
  - Creates a local Ansible virtual environment
  - Installs Docker Engine + Compose plugin
  - Creates local .env files from .env.example only when missing
  - Deploys selected services using repo deploy scripts/config

Run this on the target machine after cloning the repo.
USAGE
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        --profile)
            [[ $# -ge 2 ]] || die "--profile requires a value"
            REQUESTED_PROFILES+=("$2")
            shift 2
            ;;
        --all)
            REQUESTED_PROFILES+=("all")
            shift
            ;;
        --list)
            printf '%s\n' portainer homeassistant notifications cloudflare all
            exit 0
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

if [[ ${#REQUESTED_PROFILES[@]} -eq 0 ]]; then
    REQUESTED_PROFILES=("${PROFILE_DEFAULT}")
fi

normalize_profiles() {
    local raw item p
    local -A seen=()
    local -a out=()
    for raw in "$@"; do
        IFS=',' read -r -a parts <<< "${raw}"
        for item in "${parts[@]}"; do
            p="${item//[[:space:]]/}"
            [[ -n "${p}" ]] || continue
            case "${p}" in
                all)
                    IFS=',' read -r -a all_parts <<< "${ALL_PROFILES}"
                    for ap in "${all_parts[@]}"; do
                        [[ -n "${seen[$ap]:-}" ]] && continue
                        seen["$ap"]=1
                        out+=("$ap")
                    done
                    ;;
                portainer|homeassistant|notifications|cloudflare)
                    [[ -n "${seen[$p]:-}" ]] && continue
                    seen["$p"]=1
                    out+=("$p")
                    ;;
                *)
                    die "Unknown profile: ${p}. Supported: ${SUPPORTED_PROFILES}"
                    ;;
            esac
        done
    done
    [[ ${#out[@]} -gt 0 ]] || die "No valid profiles selected."
    printf '%s\n' "${out[@]}"
}

mapfile -t SELECTED_PROFILES < <(normalize_profiles "${REQUESTED_PROFILES[@]}")
PROFILE_CSV="$(IFS=,; printf '%s' "${SELECTED_PROFILES[*]}")"
PLAYBOOK="${REPO_ROOT}/ansible/bootstrap.yml"

[[ -f "${PLAYBOOK}" ]] || die "Bootstrap playbook not found: ${PLAYBOOK}"

command -v "${PYTHON}" >/dev/null 2>&1 || die "python3 is required. Install it first: sudo apt update && sudo apt install -y python3 python3-venv"

if ! command -v sudo >/dev/null 2>&1; then
    die "sudo is required."
fi

log "Target repo: ${REPO_ROOT}"
log "Profile(s): ${PROFILE_CSV}"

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

# If a canonical config exists, render per-service compatibility files first.
# This keeps config/homelab.env as the source of truth while preserving existing
# per-service .env locations consumed by compose/deploy scripts.
if [[ -f "${REPO_ROOT}/config/homelab.env" ]]; then
    log "Rendering per-service config from config/homelab.env..."
    RENDER_ARGS=(--config "${REPO_ROOT}/config/homelab.env")
    # Render only selected profiles to avoid creating unrelated service env files.
    RENDER_ONLY="${PROFILE_CSV}"
    RENDER_ARGS+=(--only "${RENDER_ONLY}")
    if [[ "${CHECK_MODE}" == "1" ]]; then
        RENDER_ARGS+=(--dry-run)
    fi
    "${REPO_ROOT}/scripts/render-homelab-env.sh" "${RENDER_ARGS[@]}"
else
    log "No config/homelab.env found (ok). Per-service .env.example defaults will be used where needed."
fi

export ANSIBLE_CONFIG="${REPO_ROOT}/ansible/ansible.cfg"
export ANSIBLE_LOCAL_TEMP="${HOME}/.ansible/tmp"
export ANSIBLE_REMOTE_TEMP="${HOME}/.ansible/tmp"
mkdir -p -- "${ANSIBLE_LOCAL_TEMP}"

TAGS="base,docker"
for p in "${SELECTED_PROFILES[@]}"; do
    TAGS+=",$p"
done

ANSIBLE_ARGS=(
    -i "localhost,"
    --connection local
    "${PLAYBOOK}"
    -e "homelab_repo_root=${REPO_ROOT}"
    -e "homelab_user=${USER}"
    -e "homelab_profiles=${PROFILE_CSV}"
    --tags "${TAGS}"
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
log "Selected profile(s): ${PROFILE_CSV}"
