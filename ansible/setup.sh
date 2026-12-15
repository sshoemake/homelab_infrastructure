#!/usr/bin/env bash
#
# Prepare the Ansible controller venv and validate the playbooks.
#
# Run this once on the M2 after the first release that contains ansible/.
# It is idempotent and safe to re-run after changing requirements.
#
# Optional environment:
#   ANSIBLE_VENV   Controller venv (default: ~/.local/share/homelab/ansible/venv)
#   PYTHON         Python interpreter (default: python3)

set -Eeuo pipefail
IFS=$'\n\t'

readonly SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
readonly VENV="${ANSIBLE_VENV:-${HOME}/.local/share/homelab/ansible/venv}"
readonly PYTHON="${PYTHON:-python3}"

readonly PLAYBOOKS=(
    site.yml
    update-os.yml
    bootstrap.yml
)

# Legacy playbooks are opt-in and require extra collections. Validate them when
# present but do not make them part of the default controller setup.
readonly LEGACY_PLAYBOOKS=(
    legacy/hardening-os-ssh.yml
    legacy/install-docker.yml
    legacy/install-docker-v2.yml
    legacy/install-portainer.yml
    legacy/install_apache.yml
    legacy/remove_apache.yml
)

log() {
    printf '[setup] %s\n' "$*"
}

die() {
    printf '[setup] ERROR: %s\n' "$*" >&2
    exit 1
}

command -v "${PYTHON}" >/dev/null 2>&1 \
    || die "Python interpreter not found: ${PYTHON}"

command -v ssh >/dev/null 2>&1 \
    || die "Required command is not installed: ssh"

for tool in flock timeout; do
    if ! command -v "${tool}" >/dev/null 2>&1; then
        log "WARNING: ${tool} is not installed; run.sh will run without it."
    fi
done

if [[ ! -x "${VENV}/bin/python" ]]; then
    log "Creating controller venv: ${VENV}"
    mkdir -p -- "$(dirname -- "${VENV}")"
    if ! "${PYTHON}" -m venv "${VENV}"; then
        die "Could not create the venv. Install python3-venv (sudo apt install python3-venv) and retry."
    fi
else
    log "Using existing controller venv: ${VENV}"
fi

log "Installing Python requirements."
"${VENV}/bin/python" -m pip install --upgrade pip
"${VENV}/bin/pip" install -r "${SCRIPT_DIR}/requirements.txt"

log "Installing Ansible collections."
"${VENV}/bin/ansible-galaxy" collection install \
    -r "${SCRIPT_DIR}/collections/requirements.yml"

log "Installed Ansible version:"
"${VENV}/bin/ansible-playbook" --version | sed -n '1p'

log "Validating playbook syntax."
cd "${SCRIPT_DIR}" || die "Could not enter ${SCRIPT_DIR}"
if ! ANSIBLE_CONFIG="${SCRIPT_DIR}/ansible.cfg" \
    "${VENV}/bin/ansible-playbook" --syntax-check "${PLAYBOOKS[@]}"; then
    die "Playbook syntax validation failed."
fi

legacy_present=()
for playbook in "${LEGACY_PLAYBOOKS[@]}"; do
    [[ -f "${SCRIPT_DIR}/${playbook}" ]] && legacy_present+=("${playbook}")
done

if ((${#legacy_present[@]} > 0)); then
    log "Validating legacy playbook syntax (best effort)."
    if ! ANSIBLE_CONFIG="${SCRIPT_DIR}/ansible.cfg" \
        "${VENV}/bin/ansible-playbook" --syntax-check "${legacy_present[@]}"; then
        die "Legacy playbook syntax validation failed."
    fi
fi

log "Inventory:"
ANSIBLE_CONFIG="${SCRIPT_DIR}/ansible.cfg" \
    "${VENV}/bin/ansible-playbook" --list-hosts site.yml

cat <<'NEXT'

Controller setup complete.

Before the first apply, complete these one-time host prerequisites:

  1. Create the dedicated key on the M2:
       ssh-keygen -t ed25519 -f ~/.ssh/homelab_ansible -N ""

  2. Add the public key to authorized_keys on odroidc5 and thinkc.

  3. Verify SSH and host keys from the M2 (accept only the expected fingerprints):
       ssh -i ~/.ssh/homelab_ansible odroid@odroidc5.local true
       ssh -i ~/.ssh/homelab_ansible odroid@thinkc.local true

  4. Verify passwordless sudo on each remote host:
       ssh -i ~/.ssh/homelab_ansible odroid@odroidc5.local 'sudo -n true'
       ssh -i ~/.ssh/homelab_ansible odroid@thinkc.local 'sudo -n true'

  5. Run a read-only check, then the first supervised apply:
       ./run.sh check
       ./run.sh apply

NEXT
