#!/usr/bin/env bash
#
# Home Assistant deployment and upgrade management.
#
# Supports status checks, verified backups, upgrade preflight,
# image pull testing, controlled upgrades, and transaction recovery.
#
# Usage:
#   ./homeassistant/deploy.sh {status|backup|preflight|pull-test|upgrade|recover}
#   ./homeassistant/deploy.sh --check [--host]
#   ./homeassistant/deploy.sh --help

set -Eeuo pipefail
IFS=$'\n\t'
umask 077

readonly SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
readonly PROJECT_DIR="$(cd -- "${SCRIPT_DIR}/.." && pwd)"
readonly COMPOSE_DIR="${PROJECT_DIR}/homeassistant/compose"
readonly COMPOSE_FILE="${COMPOSE_DIR}/docker-compose.yml"
readonly ENV_FILE="${COMPOSE_DIR}/.env"

readonly HA_CONFIG_DIR="${HA_CONFIG_DIR:-${HOME}/homeassistant/config}"
readonly BACKUP_ROOT="${HOME}/backups/homeassistant/upgrades"
readonly LOCK_FILE="${HOME}/backups/homeassistant/upgrade.lock"

HA_NEEDS_START=0
TEMP_ARCHIVE=""

readonly TRANSACTION_ROOT="${HOME}/backups/homeassistant/transactions"

TRANSACTION_DIR=""
TRANSACTION_ENV_BACKUP=""
TRANSACTION_RECORD=""

TARGET_IMAGE=""
TARGET_VERSION=""
TARGET_IMAGE_ID=""

PINNED_TARGET_VERSION=""
PINNED_TARGET_DIGEST=""

RESOLVED_TARGET_VERSION=""
RESOLVED_TARGET_PLATFORM=""
RESOLVED_TARGET_DIGEST=""
RESOLVED_TARGET_REPOSITORY=""
RESOLVED_TARGET_IMAGE=""

PREVIOUS_IMAGE=""
PREVIOUS_IMAGE_ID=""
PREVIOUS_VERSION=""
TRANSACTION_STATE=""
UPGRADE_EXIT_HANDLER_ACTIVE=0

log() {
    printf '[%s] %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*"
}

die() {
    log "ERROR: $*"
    exit 1
}

usage() {
    cat <<'USAGE'
Usage:
  ./homeassistant/deploy.sh {status|backup|preflight|pull-test|upgrade|reconcile|recover}
  ./homeassistant/deploy.sh --check [--host]
  ./homeassistant/deploy.sh --help

Operations:
  status      Show container state and the upstream update check
  backup      Create a verified Home Assistant configuration backup
  preflight   Check upgrade prerequisites without changing anything
  pull-test   Pull and validate the target image without installing it
  upgrade     Pull and install a target image (non-interactive)
  reconcile   Recreate Home Assistant from the current Compose configuration
              without changing the pinned image
  recover     Resume or roll back an interrupted upgrade transaction
  --check     Validate repository paths and required files, then exit
  --help      Show this help

Flags:
  --host      With --check, also require the host-only compose/.env file.
  --target-version VERSION
              Pin the Home Assistant version to install (YYYY.M.P).
              Requires --target-digest. Valid with preflight, pull-test,
              and upgrade.
  --target-digest DIGEST
              Pin the exact image digest (sha256:...). Requires
              --target-version. Valid with preflight, pull-test, and upgrade.

Without --target-version/--target-digest, the upgrade target version is read
from the upstream stable image label. The upgrade operation does not prompt.
USAGE
}

validate_pinned_target() {
    local version="$1"
    local digest="$2"

    [[ "${version}" =~ ^[0-9]{4}\.[0-9]{1,2}\.[0-9]{1,2}$ ]] \
        || die "Invalid pinned Home Assistant version: ${version}"

    [[ "${digest}" =~ ^sha256:[a-f0-9]{64}$ ]] \
        || die "Invalid pinned Home Assistant digest: ${digest}"
}

version_is_newer() {
    local current="$1"
    local candidate="$2"

    python3 - "${current}" "${candidate}" <<'PYTHON'
import re
import sys

pattern = re.compile(r"([0-9]{4})\.([0-9]{1,2})\.([0-9]{1,2})")


def parts(version):
    match = pattern.fullmatch(version)
    if not match:
        raise SystemExit(2)
    return tuple(int(value) for value in match.groups())


current = parts(sys.argv[1])
candidate = parts(sys.argv[2])
raise SystemExit(0 if candidate > current else 1)
PYTHON
}

CHECK_FAILURES=0

check_ok()   { printf '  ok   %s\n' "$*"; }
check_skip() { printf '  skip %s\n' "$*"; }
check_fail() {
    printf '  FAIL %s\n' "$*" >&2
    CHECK_FAILURES=$((CHECK_FAILURES + 1))
}

check_repo_file() {
    local label="$1" path="$2"

    case "${path}" in
        "${PROJECT_DIR}"/*) ;;
        *) check_fail "${label} is outside the repository: ${path}"; return 0 ;;
    esac

    if [[ -f "${path}" ]]; then
        check_ok "${label}: ${path}"
    else
        check_fail "${label} not found: ${path}"
    fi
}

# Validate repository assets without Docker, a TTY, or host-only files.
# --host additionally requires the local .env that only exists on the M2.
preflight_check() {
    local host_mode="${1:-0}"

    CHECK_FAILURES=0
    log "Home Assistant preflight check"
    log "Repository: ${PROJECT_DIR}"

    check_repo_file "Compose file" "${COMPOSE_FILE}"
    check_repo_file "Environment example" "${COMPOSE_DIR}/.env.example"
    check_repo_file "Backup sync script" "${PROJECT_DIR}/homeassistant/backup/sync.sh"
    check_repo_file "Update checker" "${PROJECT_DIR}/updates/update_check.sh"

    if [[ "${host_mode}" == "1" ]]; then
        check_repo_file "Environment file" "${ENV_FILE}"
    elif [[ -f "${ENV_FILE}" ]]; then
        check_ok "Environment file: ${ENV_FILE}"
    else
        check_skip "Environment file is host-only: ${ENV_FILE}"
    fi

    if [[ "${CHECK_FAILURES}" -gt 0 ]]; then
        printf 'Preflight failed: %s problem(s).\n' "${CHECK_FAILURES}" >&2
        return 1
    fi

    log "Preflight OK."
    return 0
}

compose() {
    docker compose \
        --project-directory "${COMPOSE_DIR}" \
        --env-file "${ENV_FILE}" \
        -f "${COMPOSE_FILE}" \
        "$@"
}

set_ha_image() {
    local image="${1:-}"

    [[ "${image}" =~ ^ghcr\.io/home-assistant/home-assistant@sha256:[a-f0-9]{64}$ ]] \
        || die "Invalid Home Assistant image reference."

    python3 - "${ENV_FILE}" "${image}" <<'PYTHON' \
        || die "Could not safely update the Home Assistant image reference."
import os
import re
import stat
import sys
import tempfile
from pathlib import Path

path = Path(sys.argv[1])
image = sys.argv[2]

if not re.fullmatch(
    r"ghcr\.io/home-assistant/home-assistant@sha256:[a-f0-9]{64}",
    image,
):
    raise SystemExit("Invalid image reference")

original = path.read_bytes()
lines = original.splitlines(keepends=True)
matches = [i for i, line in enumerate(lines) if line.startswith(b"HA_IMAGE=")]

if len(matches) != 1:
    raise SystemExit("Expected exactly one HA_IMAGE entry")

ending = b"\n" if lines[matches[0]].endswith(b"\n") else b""
lines[matches[0]] = b"HA_IMAGE=" + image.encode() + ending

mode = stat.S_IMODE(path.stat().st_mode)
fd, temporary = tempfile.mkstemp(prefix=".env.", dir=str(path.parent))

try:
    with os.fdopen(fd, "wb") as output:
        output.writelines(lines)
        output.flush()
        os.fsync(output.fileno())

    os.chmod(temporary, mode)
    os.replace(temporary, path)

    directory_fd = os.open(path.parent, os.O_RDONLY)
    try:
        os.fsync(directory_fd)
    finally:
        os.close(directory_fd)
finally:
    if os.path.exists(temporary):
        os.unlink(temporary)
PYTHON
}


restore_transaction_env() {
    [[ -n "${TRANSACTION_ENV_BACKUP}" ]] \
        || die "Transaction environment backup path is not set."

    [[ -f "${TRANSACTION_ENV_BACKUP}" ]] \
        || die "Transaction environment backup is missing."

    [[ -f "${ENV_FILE}" ]] \
        || die "Current Home Assistant .env file is missing."

    python3 - "${TRANSACTION_ENV_BACKUP}" "${ENV_FILE}" <<'PYTHON' \
        || die "Could not safely restore the Home Assistant .env file."
import os
import re
import stat
import sys
import tempfile
from pathlib import Path

source = Path(sys.argv[1])
destination = Path(sys.argv[2])

original = source.read_bytes()
lines = original.splitlines()

matches = [line for line in lines if line.startswith(b"HA_IMAGE=")]

if len(matches) != 1:
    raise SystemExit("Backup must contain exactly one HA_IMAGE entry")

image = matches[0].split(b"=", 1)[1].decode("ascii")

if not re.fullmatch(
    r"ghcr\.io/home-assistant/home-assistant@sha256:[a-f0-9]{64}",
    image,
):
    raise SystemExit("Backup contains an invalid HA_IMAGE reference")

mode = stat.S_IMODE(destination.stat().st_mode)
fd, temporary = tempfile.mkstemp(
    prefix=".env.restore.",
    dir=str(destination.parent),
)

try:
    with os.fdopen(fd, "wb") as output:
        output.write(original)
        output.flush()
        os.fsync(output.fileno())

    os.chmod(temporary, mode)
    os.replace(temporary, destination)

    directory_fd = os.open(destination.parent, os.O_RDONLY)
    try:
        os.fsync(directory_fd)
    finally:
        os.close(directory_fd)
finally:
    if os.path.exists(temporary):
        os.unlink(temporary)
PYTHON
}


verify_homeassistant_runtime() {
    [[ "$#" -eq 3 ]] \
        || die "Runtime verification requires image, image ID, and version."

    local expected_image="$1"
    local expected_image_id="$2"
    local expected_version="$3"
    local actual_image
    local actual_image_id
    local actual_version
    local running
    local configured_image
    local http_ready=0

    [[ "$(grep -c '^HA_IMAGE=' "${ENV_FILE}" || true)" == "1" ]] \
        || die "Runtime verification requires exactly one HA_IMAGE entry."

    configured_image="$(grep '^HA_IMAGE=' "${ENV_FILE}" | cut -d= -f2-)"

    [[ "${configured_image}" == "${expected_image}" ]] \
        || die "Configured Home Assistant image does not match expected image."

    docker inspect homeassistant >/dev/null 2>&1 \
        || die "Home Assistant container does not exist."

    actual_image="$(docker inspect homeassistant --format '{{.Config.Image}}')" \
        || die "Could not inspect Home Assistant image."

    actual_image_id="$(docker inspect homeassistant --format '{{.Image}}')" \
        || die "Could not inspect Home Assistant image ID."

    running="$(docker inspect homeassistant --format '{{.State.Running}}')" \
        || die "Could not inspect Home Assistant running state."

    [[ "${actual_image}" == "${expected_image}" ]] \
        || die "Running Home Assistant image does not match expected image."

    [[ "${actual_image_id}" == "${expected_image_id}" ]] \
        || die "Running Home Assistant image ID does not match expected image ID."

    [[ "${running}" == "true" ]] \
        || die "Home Assistant container is not running."

    local version_ready=0

    for _ in {1..60}; do
        http_ready=0
        version_ready=0

        if curl --fail --silent --output /dev/null \
            --proto-default http --max-time 5 localhost:8123/; then
            http_ready=1
        fi

        if [[ -f "${HA_CONFIG_DIR}/.HA_VERSION" ]]; then
            actual_version="$(cat "${HA_CONFIG_DIR}/.HA_VERSION")" \
                || die "Could not read installed Home Assistant version."
            if [[ "${actual_version}" == "${expected_version}" ]]; then
                version_ready=1
            fi
        else
            actual_version="unavailable"
        fi

        if (( http_ready == 1 && version_ready == 1 )); then
            break
        fi

        sleep 5
    done

    (( http_ready == 1 )) \
        || die "Home Assistant did not become HTTP-ready within 5 minutes."

    (( version_ready == 1 )) \
        || die "Home Assistant did not report expected version ${expected_version} within 5 minutes (last reported: ${actual_version:-unavailable})."

    log "Home Assistant runtime verification passed."
    log "Image: ${actual_image}"
    log "Image ID: ${actual_image_id}"
    log "Version: ${actual_version}"
}


check_no_unfinished_transaction() {
    [[ -d "${TRANSACTION_ROOT}" ]] || return 0

    python3 - "${TRANSACTION_ROOT}" <<'PYTHON'
import sys
from pathlib import Path

root = Path(sys.argv[1])

terminal_states = {"COMMITTED", "ROLLED_BACK"}
unfinished_states = {"PREPARED", "UPGRADING", "ROLLING_BACK"}

for directory in sorted(root.iterdir()):
    if not directory.is_dir():
        raise SystemExit(f"Unexpected transaction-root entry: {directory.name}")

    record = directory / "transaction.txt"

    if not record.is_file():
        raise SystemExit(
            f"Incomplete transaction directory requires inspection: {directory.name}"
        )

    lines = record.read_text().splitlines()
    states = [line.split("=", 1)[1] for line in lines
              if line.startswith("state=")]

    if len(states) != 1:
        raise SystemExit(
            f"Invalid transaction state record: {directory.name}"
        )

    state = states[0]

    if state in unfinished_states:
        raise SystemExit(
            f"Unfinished transaction found: {directory.name} ({state}). "
            "Recovery is required before another upgrade."
        )

    if state not in terminal_states:
        raise SystemExit(
            f"Unknown transaction state in {directory.name}: {state}"
        )

print("No unfinished Home Assistant transactions found.")
PYTHON
}


create_transaction() {
    [[ "$#" -eq 3 ]] || die "Transaction creation requires target image, version, and image ID."

    local target_image="$1"
    local target_version="$2"
    local target_image_id="$3"
    local previous_image
    local previous_image_id
    local previous_running
    local previous_version
    local timestamp
    local temporary_record

    [[ -f "${ENV_FILE}" ]] || die "Cannot create transaction: .env is missing."

    [[ "$(grep -c '^HA_IMAGE=' "${ENV_FILE}" || true)" == "1" ]] \
        || die "Transaction requires exactly one HA_IMAGE entry in .env."

    previous_image="$(docker inspect homeassistant --format '{{.Config.Image}}')" \
        || die "Could not read the current Home Assistant image."

    previous_image_id="$(docker inspect homeassistant --format '{{.Image}}')" \
        || die "Could not read the current Home Assistant image ID."

    previous_running="$(docker inspect homeassistant --format '{{.State.Running}}')" \
        || die "Could not read the current Home Assistant running state."

    [[ "${previous_running}" == "true" ]] \
        || die "Cannot create transaction: Home Assistant is not running."

    previous_version="$(cat "${HA_CONFIG_DIR}/.HA_VERSION")" \
        || die "Could not read the current Home Assistant version."

    [[ "$(grep '^HA_IMAGE=' "${ENV_FILE}" | cut -d= -f2-)" == "${previous_image}" ]] \
        || die "Cannot create transaction: .env does not match the running image."

    [[ -n "${target_image}" && -n "${target_version}" && -n "${target_image_id}" ]] \
        || die "Target transaction details are incomplete."

    [[ "${target_image}" =~ ^ghcr\.io/home-assistant/home-assistant@sha256:[a-f0-9]{64}$ ]] \
        || die "Target Home Assistant image reference is invalid."

    [[ "${target_image_id}" =~ ^sha256:[a-f0-9]{64}$ ]] \
        || die "Target Home Assistant image ID is invalid."

    [[ "${target_version}" =~ ^[0-9]{4}\.[0-9]{1,2}\.[0-9]{1,2}$ ]] \
        || die "Target Home Assistant version is invalid."

    [[ "${previous_image}" =~ ^ghcr\.io/home-assistant/home-assistant@sha256:[a-f0-9]{64}$ ]] \
        || die "Previous Home Assistant image reference is invalid."

    [[ "${previous_image_id}" =~ ^sha256:[a-f0-9]{64}$ ]] \
        || die "Previous Home Assistant image ID is invalid."

    [[ "${previous_version}" =~ ^[0-9]{4}\.[0-9]{1,2}\.[0-9]{1,2}$ ]] \
        || die "Previous Home Assistant version is invalid."

    mkdir -p "${TRANSACTION_ROOT}"
    chmod 700 "${TRANSACTION_ROOT}"

    timestamp="$(date -u '+%Y%m%dT%H%M%SZ')"
    TRANSACTION_DIR="${TRANSACTION_ROOT}/${timestamp}"
    mkdir -m 700 "${TRANSACTION_DIR}" \
        || die "Could not create transaction directory: ${TRANSACTION_DIR}"

    TRANSACTION_ENV_BACKUP="${TRANSACTION_DIR}/.env.before"
    TRANSACTION_RECORD="${TRANSACTION_DIR}/transaction.txt"

    cp -p -- "${ENV_FILE}" "${TRANSACTION_ENV_BACKUP}" \
        || die "Could not preserve the original .env file."
    chmod 600 "${TRANSACTION_ENV_BACKUP}" \
        || die "Could not secure the transaction .env backup."

    temporary_record="${TRANSACTION_RECORD}.tmp"

    {
        printf 'transaction_timestamp=%s\n' "${timestamp}"
        printf 'state=PREPARED\n'
        printf 'previous_image=%s\n' "${previous_image}"
        printf 'previous_image_id=%s\n' "${previous_image_id}"
        printf 'previous_version=%s\n' "${previous_version}"
        printf 'target_image=%s\n' "${target_image}"
        printf 'target_image_id=%s\n' "${target_image_id}"
        printf 'target_version=%s\n' "${target_version}"
        printf 'env_backup=%s\n' "$(basename "${TRANSACTION_ENV_BACKUP}")"
    } > "${temporary_record}" || die "Could not write transaction record."

    chmod 600 "${temporary_record}" \
        || die "Could not secure the transaction record."

    mv -- "${temporary_record}" "${TRANSACTION_RECORD}" \
        || die "Could not finalize transaction record."

    log "Transaction record prepared: ${TRANSACTION_DIR}"
    load_transaction
}

update_transaction_state() {
    [[ "$#" -eq 1 ]] || die "Transaction state update requires exactly one state."

    local new_state="$1"
    local temporary_record

    case "${new_state}" in
        PREPARED|UPGRADING|COMMITTED|ROLLING_BACK|ROLLED_BACK)
            ;;
        *)
            die "Invalid transaction state: ${new_state}"
            ;;
    esac

    [[ -f "${TRANSACTION_RECORD}" ]] \
        || die "Transaction record does not exist."

    temporary_record="${TRANSACTION_RECORD}.tmp"

    python3 - "${TRANSACTION_RECORD}" "${temporary_record}" "${new_state}" <<'PYTHON' \
        || die "Could not safely update the transaction state."

import os
import stat
import sys
from pathlib import Path

record = Path(sys.argv[1])
temporary = Path(sys.argv[2])
new_state = sys.argv[3]

original = record.read_bytes()
lines = original.splitlines(keepends=True)

matches = [
    index
    for index, line in enumerate(lines)
    if line.startswith(b"state=")
]

if len(matches) != 1:
    raise SystemExit("Expected exactly one state entry")

current_state = (
    lines[matches[0]].decode("ascii").rstrip("\r\n").split("=", 1)[1]
)

allowed_transitions = {
    "PREPARED": {"UPGRADING", "ROLLING_BACK", "ROLLED_BACK"},
    "UPGRADING": {"COMMITTED", "ROLLING_BACK"},
    "ROLLING_BACK": {"ROLLED_BACK"},
    "COMMITTED": set(),
    "ROLLED_BACK": set(),
}

if new_state not in allowed_transitions.get(current_state, set()):
    raise SystemExit(
        f"Invalid transaction transition: {current_state} -> {new_state}"
    )

ending = b"\n" if lines[matches[0]].endswith(b"\n") else b""
lines[matches[0]] = b"state=" + new_state.encode() + ending

mode = stat.S_IMODE(record.stat().st_mode)

try:
    with temporary.open("xb") as output:
        output.writelines(lines)
        output.flush()
        os.fsync(output.fileno())

    os.chmod(temporary, mode)
    os.replace(temporary, record)

    directory_fd = os.open(record.parent, os.O_RDONLY)
    try:
        os.fsync(directory_fd)
    finally:
        os.close(directory_fd)
finally:
    if temporary.exists():
        temporary.unlink()
PYTHON

    TRANSACTION_STATE="${new_state}"
    log "Transaction state updated: ${new_state}"
}

load_transaction() {
    [[ -n "${TRANSACTION_RECORD}" && -f "${TRANSACTION_RECORD}" ]] \
        || die "Transaction record is missing."

    [[ -n "${TRANSACTION_DIR}" && -d "${TRANSACTION_DIR}" ]] \
        || die "Transaction directory is missing."

    [[ "$(dirname -- "${TRANSACTION_RECORD}")" == "${TRANSACTION_DIR}" ]] \
        || die "Transaction record is outside the transaction directory."

    [[ "${TRANSACTION_DIR}" == "${TRANSACTION_ROOT}/"* ]] \
        || die "Transaction directory is outside the transaction root."

    local parsed

    parsed="$(python3 - "${TRANSACTION_RECORD}" "${TRANSACTION_DIR}" <<'PYTHON'
import re
import sys
from pathlib import Path

record = Path(sys.argv[1])
directory = Path(sys.argv[2])

expected = {
    "transaction_timestamp",
    "state",
    "previous_image",
    "previous_image_id",
    "previous_version",
    "target_image",
    "target_image_id",
    "target_version",
    "env_backup",
}

values = {}

for line in record.read_text().splitlines():
    if "=" not in line:
        raise SystemExit("Malformed transaction record line.")
    key, value = line.split("=", 1)
    if key not in expected or key in values or not value:
        raise SystemExit(f"Unexpected, duplicate, or empty field: {key}")
    values[key] = value

if set(values) != expected:
    raise SystemExit("Transaction record is missing required fields.")

if not re.fullmatch(r"[0-9]{8}T[0-9]{6}Z", values["transaction_timestamp"]):
    raise SystemExit("Invalid transaction timestamp.")

if values["state"] not in {
    "PREPARED", "UPGRADING", "COMMITTED",
    "ROLLING_BACK", "ROLLED_BACK",
}:
    raise SystemExit("Invalid transaction state.")

image_pattern = r"ghcr\.io/home-assistant/home-assistant@sha256:[a-f0-9]{64}"
id_pattern = r"sha256:[a-f0-9]{64}"
version_pattern = r"[0-9]{4}\.[0-9]{1,2}\.[0-9]{1,2}"

for key in ("previous_image", "target_image"):
    if not re.fullmatch(image_pattern, values[key]):
        raise SystemExit(f"Invalid image reference: {key}")

for key in ("previous_image_id", "target_image_id"):
    if not re.fullmatch(id_pattern, values[key]):
        raise SystemExit(f"Invalid image ID: {key}")

for key in ("previous_version", "target_version"):
    if not re.fullmatch(version_pattern, values[key]):
        raise SystemExit(f"Invalid version: {key}")

if values["env_backup"] != ".env.before":
    raise SystemExit("Invalid transaction environment backup filename.")

backup = directory / values["env_backup"]
if not backup.is_file():
    raise SystemExit("Transaction environment backup is missing.")

print("\t".join(values[key] for key in (
    "state",
    "previous_image",
    "previous_image_id",
    "previous_version",
    "target_image",
    "target_image_id",
    "target_version",
    "env_backup",
)))
PYTHON
)" || die "Transaction record validation failed."

    IFS=$'\t' read -r \
        TRANSACTION_STATE \
        PREVIOUS_IMAGE \
        PREVIOUS_IMAGE_ID \
        PREVIOUS_VERSION \
        TARGET_IMAGE \
        TARGET_IMAGE_ID \
        TARGET_VERSION \
        TRANSACTION_ENV_BACKUP_NAME <<< "${parsed}"

    TRANSACTION_ENV_BACKUP="${TRANSACTION_DIR}/${TRANSACTION_ENV_BACKUP_NAME}"

    log "Transaction record validated: ${TRANSACTION_STATE}"
}

cleanup() {
    local exit_code=$?

    trap - EXIT

    if [[ -n "${TEMP_ARCHIVE}" && -f "${TEMP_ARCHIVE}" ]]; then
        rm -f -- "${TEMP_ARCHIVE}"
    fi

    if (( HA_NEEDS_START )); then
        log "Ensuring Home Assistant is started."

        if compose start homeassistant; then
            log "Home Assistant start command completed."
        else
            log "ERROR: Could not restart Home Assistant."
            exit_code=1
        fi
    fi

    exit "${exit_code}"
}

run_backup_safely() {
    (
        trap cleanup EXIT
        backup
    )
}

rollback_transaction() {
    case "${TRANSACTION_STATE}" in
        UPGRADING)
            update_transaction_state ROLLING_BACK
            ;;
        ROLLING_BACK)
            log "Resuming an incomplete rollback."
            ;;
        *)
            die "Cannot roll back transaction in state: ${TRANSACTION_STATE}"
            ;;
    esac

    log "Restoring the previous Home Assistant configuration."

    restore_transaction_env

    log "Recreating Home Assistant with the previous image."

    compose up -d --force-recreate homeassistant \
        || die "Could not recreate Home Assistant during rollback."

    verify_homeassistant_runtime \
        "${PREVIOUS_IMAGE}" \
        "${PREVIOUS_IMAGE_ID}" \
        "${PREVIOUS_VERSION}"

    log "Creating a fresh backup of the restored installation."

    run_backup_safely \
        || die "Rollback succeeded, but the recovery backup failed."

    update_transaction_state ROLLED_BACK

    log "Home Assistant rollback completed successfully."
}

recover() {
    [[ -d "${TRANSACTION_ROOT}" ]] \
        || die "No Home Assistant transaction directory exists."

    local unfinished_transaction

    unfinished_transaction="$(python3 - "${TRANSACTION_ROOT}" <<'PYTHON'
import sys
from pathlib import Path

root = Path(sys.argv[1])
terminal_states = {"COMMITTED", "ROLLED_BACK"}
unfinished_states = {"PREPARED", "UPGRADING", "ROLLING_BACK"}

unfinished = []

for directory in sorted(root.iterdir()):
    if not directory.is_dir():
        raise SystemExit(
            f"Unexpected transaction-root entry: {directory.name}"
        )

    record = directory / "transaction.txt"

    if not record.is_file():
        raise SystemExit(
            f"Incomplete transaction directory requires inspection: {directory.name}"
        )

    lines = record.read_text().splitlines()
    states = [
        line.split("=", 1)[1]
        for line in lines
        if line.startswith("state=")
    ]

    if len(states) != 1:
        raise SystemExit(
            f"Invalid transaction state record: {directory.name}"
        )

    state = states[0]

    if state in unfinished_states:
        unfinished.append(directory)
    elif state not in terminal_states:
        raise SystemExit(
            f"Unknown transaction state in {directory.name}: {state}"
        )

if len(unfinished) != 1:
    raise SystemExit(
        f"Expected exactly one unfinished transaction; found {len(unfinished)}."
    )

print(unfinished[0])
PYTHON
)" || die "Could not identify one valid unfinished transaction."

    TRANSACTION_DIR="${unfinished_transaction}"
    TRANSACTION_RECORD="${TRANSACTION_DIR}/transaction.txt"

    load_transaction

    log "Recovering transaction: ${TRANSACTION_DIR}"

    case "${TRANSACTION_STATE}" in
        PREPARED)
            log "Transaction stopped before the upgrade began."
            verify_homeassistant_runtime \
                "${PREVIOUS_IMAGE}" \
                "${PREVIOUS_IMAGE_ID}" \
                "${PREVIOUS_VERSION}"
            update_transaction_state ROLLED_BACK
            log "Prepared transaction safely closed; installation unchanged."
            ;;
        UPGRADING|ROLLING_BACK)
            rollback_transaction
            ;;
        *)
            die "Transaction is not recoverable in state: ${TRANSACTION_STATE}"
            ;;
    esac
}

backup() {
    local timestamp
    local backup_dir
    local archive
    local metadata
    local checksum
    local current_image
    local image_id
    local current_version
    local configured_image

    timestamp="$(date -u '+%Y%m%dT%H%M%SZ')"
    backup_dir="${BACKUP_ROOT}/${timestamp}"

    mkdir -m 700 "${backup_dir}" \
        || die "Backup directory already exists or could not be created: ${backup_dir}"
    chmod 700 "${BACKUP_ROOT}" "${backup_dir}"

    [[ -d "${HA_CONFIG_DIR}" ]] \
        || die "Home Assistant configuration directory not found."

    [[ -f "${ENV_FILE}" ]] \
        || die "Home Assistant .env file not found."

    [[ -f "${COMPOSE_FILE}" ]] \
        || die "Home Assistant Compose file not found."

    docker inspect homeassistant >/dev/null 2>&1 \
        || die "Home Assistant container does not exist."

    [[ "$(docker inspect homeassistant --format '{{.State.Running}}')" == "true" ]] \
        || die "Home Assistant is not running."

    current_image="$(docker inspect homeassistant --format '{{.Config.Image}}')"
    image_id="$(docker inspect homeassistant --format '{{.Image}}')"
    configured_image="$(grep '^HA_IMAGE=' "${ENV_FILE}" | cut -d= -f2-)"

    [[ -n "${configured_image}" ]] \
        || die "HA_IMAGE is missing from .env."

    [[ "${current_image}" == "${configured_image}" ]] \
        || die "Configured image and running image do not match."

    current_version="$(cat "${HA_CONFIG_DIR}/.HA_VERSION" 2>/dev/null || echo unknown)"

    sudo -v || die "Sudo authorization failed."

    archive="${backup_dir}/homeassistant-config-${timestamp}.tar.gz"
    metadata="${backup_dir}/metadata.txt"
    checksum="${archive}.sha256"
    TEMP_ARCHIVE="${archive}.tmp"

    log "Preparing Home Assistant configuration backup."
    log "Current version: ${current_version}"
    log "Current image: ${current_image}"
    log "Configuration size: $(du -sh "${HA_CONFIG_DIR}" | awk '{print $1}')"

    log "Stopping Home Assistant cleanly."

    HA_NEEDS_START=1
    compose stop homeassistant

    log "Creating configuration archive."

    sudo tar \
        --create \
        --gzip \
        --file="${TEMP_ARCHIVE}" \
        --numeric-owner \
        --acls \
        --xattrs \
        --directory="$(dirname "${HA_CONFIG_DIR}")" \
        config

    sudo chown "$(id -u):$(id -g)" "${TEMP_ARCHIVE}"

    log "Validating archive."

    tar -tzf "${TEMP_ARCHIVE}" >/dev/null \
        || die "Archive integrity validation failed."

    mv -- "${TEMP_ARCHIVE}" "${archive}"
    TEMP_ARCHIVE=""

    sha256sum "${archive}" > "${checksum}"

    log "Restarting Home Assistant."

    compose start homeassistant

    log "Checking Home Assistant container and HTTP readiness."

    for _ in {1..30}; do
        if [[ "$(docker inspect homeassistant --format '{{.State.Running}}' 2>/dev/null || true)" == "true" ]]; then
            break
        fi
        sleep 2
    done

    [[ "$(docker inspect homeassistant --format '{{.State.Running}}')" == "true" ]] \
        || die "Home Assistant did not restart."

    local http_ready=0
    for _ in {1..60}; do
        if curl --fail --silent --output /dev/null \
	    --proto-default http --max-time 5 localhost:8123/; then
            http_ready=1
            break
        fi
        sleep 5
    done
    (( http_ready == 1 )) \
        || die "Home Assistant did not become HTTP-ready within 5 minutes."

    HA_NEEDS_START=0

    cat > "${metadata}" <<META
backup_timestamp=${timestamp}
backup_type=configuration
home_assistant_version=${current_version}
previous_image=${current_image}
previous_image_id=${image_id}
archive=$(basename "${archive}")
checksum=$(basename "${checksum}")
META

    chmod 600 "${archive}" "${checksum}" "${metadata}"

    log "Backup completed successfully."
    log "Archive: ${archive}"
    log "Checksum: ${checksum}"
    log "Metadata: ${metadata}"
    log "Archive size: $(du -h "${archive}" | awk '{print $1}')"

    (
        cd "${backup_dir}"
        sha256sum --check "$(basename "${checksum}")"
    ) || die "Final SHA-256 verification failed."

    log "Home Assistant backup operation completed."
}


status() {
    local configured_image
    local current_image
    local running
    local version
    local http_status

    [[ -f "${ENV_FILE}" ]] || die "Home Assistant .env file not found."

    configured_image="$(grep '^HA_IMAGE=' "${ENV_FILE}" | cut -d= -f2-)"
    [[ -n "${configured_image}" ]] || die "HA_IMAGE is missing from .env."

    echo "===== HOME ASSISTANT STATUS ====="

    if ! docker inspect homeassistant >/dev/null 2>&1; then
        echo "Container: NOT FOUND"
    else
        running="$(docker inspect homeassistant --format '{{.State.Running}}')"
        current_image="$(docker inspect homeassistant --format '{{.Config.Image}}')"
        version="$(cat "${HA_CONFIG_DIR}/.HA_VERSION" 2>/dev/null || echo unknown)"

        echo "Container: homeassistant"
        echo "Running: ${running}"
        echo "Installed version: ${version}"
        echo "Configured image: ${configured_image}"
        echo "Container image: ${current_image}"

        if [[ "${configured_image}" == "${current_image}" ]]; then
            echo "Image configuration: MATCH"
        else
            echo "Image configuration: MISMATCH"
        fi

        http_status="$(curl --silent --output /dev/null \
            --write-out '%{http_code}' \
            --proto-default http --max-time 5 localhost:8123/ || true)"

        echo "HTTP status: ${http_status:-unavailable}"
    fi

    echo
    echo "===== UPDATE CHECKER ====="
    bash "${PROJECT_DIR}/updates/update_check.sh" --json
}


resolve_target() {
    local current_version="$1"
    local update_json
    local target_fields
    local latest_version
    local platform
    local update_status
    local platform_digest
    local repository

    if [[ -n "${PINNED_TARGET_DIGEST}" ]]; then
        version_is_newer "${current_version}" "${PINNED_TARGET_VERSION}" \
            || die "Pinned target version ${PINNED_TARGET_VERSION} is not newer than installed version ${current_version}."

        RESOLVED_TARGET_VERSION="${PINNED_TARGET_VERSION}"
        RESOLVED_TARGET_PLATFORM="linux/arm64"
        RESOLVED_TARGET_DIGEST="${PINNED_TARGET_DIGEST}"
        RESOLVED_TARGET_REPOSITORY="home-assistant/home-assistant"
        RESOLVED_TARGET_IMAGE="ghcr.io/${RESOLVED_TARGET_REPOSITORY}@${RESOLVED_TARGET_DIGEST}"

        log "Using pinned Home Assistant target."
        return 0
    fi

    log "Running update checker."
    update_json="$(bash "${PROJECT_DIR}/updates/update_check.sh" --json)" \
        || die "Update checker failed."

    target_fields="$(python3 -c '
import json
import sys

data = json.load(sys.stdin)
items = [
    item for item in data.get("updates", [])
    if item.get("service") == "Home Assistant"
]

if len(items) != 1:
    raise SystemExit("Expected exactly one Home Assistant update result")

item = items[0]
fields = (
    item.get("latest_version", ""),
    item.get("platform", ""),
    item.get("status", ""),
    item.get("platform_digest", ""),
    item.get("repository", ""),
)

if not all(fields):
    raise SystemExit("Update checker returned incomplete Home Assistant data")

print("\t".join(fields))
' <<< "${update_json}")" || die "Could not parse Home Assistant update data."

    IFS=$'\t' read -r latest_version platform update_status platform_digest repository \
        <<< "${target_fields}"

    [[ "${repository}" == "home-assistant/home-assistant" ]] \
        || die "Unexpected Home Assistant image repository: ${repository}"

    [[ "${platform}" == "linux/arm64" ]] \
        || die "Unexpected target platform: ${platform}"

    [[ "${platform_digest}" =~ ^sha256:[a-f0-9]{64}$ ]] \
        || die "Invalid ARM64 image digest returned by update checker."

    [[ "${update_status}" == "UPDATE_AVAILABLE" ]] \
        || die "Home Assistant update status is ${update_status}, not UPDATE_AVAILABLE."

    RESOLVED_TARGET_VERSION="${latest_version}"
    RESOLVED_TARGET_PLATFORM="${platform}"
    RESOLVED_TARGET_DIGEST="${platform_digest}"
    RESOLVED_TARGET_REPOSITORY="${repository}"
    RESOLVED_TARGET_IMAGE="ghcr.io/${repository}@${platform_digest}"
}


preflight() {
    local configured_image
    local current_image
    local current_image_id
    local current_version
    local target_image
    local backup_name
    local backup_dir
    local metadata
    local archive_name
    local checksum_name
    local previous_image
    local previous_image_id
    local backup_version
    local archive
    local archive_listing

    log "Checking Home Assistant upgrade prerequisites."

    [[ "$(uname -m)" == "aarch64" ]] \
        || die "This upgrade procedure requires an ARM64 host."

    [[ -f "${ENV_FILE}" ]] || die "Home Assistant .env file not found."
    [[ -f "${COMPOSE_FILE}" ]] || die "Home Assistant Compose file not found."
    [[ -d "${HA_CONFIG_DIR}" ]] || die "Home Assistant configuration directory not found."

    docker inspect homeassistant >/dev/null 2>&1 \
        || die "Home Assistant container does not exist."

    [[ "$(docker inspect homeassistant --format '{{.State.Running}}')" == "true" ]] \
        || die "Home Assistant is not running."

    configured_image="$(grep '^HA_IMAGE=' "${ENV_FILE}" | cut -d= -f2-)"
    current_image="$(docker inspect homeassistant --format '{{.Config.Image}}')"
    current_image_id="$(docker inspect homeassistant --format '{{.Image}}')"
    current_version="$(cat "${HA_CONFIG_DIR}/.HA_VERSION" 2>/dev/null || echo unknown)"

    [[ -n "${configured_image}" ]] || die "HA_IMAGE is missing from .env."
    [[ "${configured_image}" == "${current_image}" ]] \
        || die "Configured image and running image do not match."

    resolve_target "${current_version}"

    target_image="${RESOLVED_TARGET_IMAGE}"

    [[ "${target_image}" != "${current_image}" ]] \
        || die "Target image is already configured."

    log "Current version: ${current_version}"
    log "Target version: ${RESOLVED_TARGET_VERSION}"
    log "Target platform: ${RESOLVED_TARGET_PLATFORM}"
    log "Target image: ${target_image}"

    [[ -d "${BACKUP_ROOT}" ]] || die "Upgrade backup directory not found."

    backup_name="$(
        find "${BACKUP_ROOT}" -mindepth 1 -maxdepth 1 -type d -printf '%f\n' \
            | sort | tail -n 1
    )"

    [[ "${backup_name}" =~ ^[0-9]{8}T[0-9]{6}Z$ ]] \
        || die "No valid timestamped upgrade backup directory found."

    backup_dir="${BACKUP_ROOT}/${backup_name}"
    metadata="${backup_dir}/metadata.txt"

    [[ -f "${metadata}" ]] || die "Backup metadata is missing."

    metadata_value() {
        awk -F= -v key="$1" '$1 == key {sub(/^[^=]*=/, ""); print; exit}' "${metadata}"
    }

    archive_name="$(metadata_value archive)"
    checksum_name="$(metadata_value checksum)"
    previous_image="$(metadata_value previous_image)"
    previous_image_id="$(metadata_value previous_image_id)"
    backup_version="$(metadata_value home_assistant_version)"

    [[ -n "${archive_name}" && "${archive_name}" == "$(basename "${archive_name}")" ]] \
        || die "Invalid archive filename in backup metadata."

    [[ -n "${checksum_name}" && "${checksum_name}" == "$(basename "${checksum_name}")" ]] \
        || die "Invalid checksum filename in backup metadata."

    archive="${backup_dir}/${archive_name}"

    [[ -f "${archive}" && -f "${backup_dir}/${checksum_name}" ]] \
        || die "Backup archive or checksum file is missing."

    [[ "${previous_image}" == "${current_image}" ]] \
        || die "Latest backup image does not match the running image."

    [[ "${previous_image_id}" == "${current_image_id}" ]] \
        || die "Latest backup image ID does not match the running container."

    [[ "${backup_version}" == "${current_version}" ]] \
        || die "Latest backup version does not match the installed version."

    (
        cd "${backup_dir}"
        sha256sum --check --status "${checksum_name}"
    ) || die "Latest backup checksum verification failed."

    archive_listing="$(tar -tzf "${archive}")" \
        || die "Could not read backup archive: ${archive}"
    grep -Fxq 'config/.HA_VERSION' <<< "${archive_listing}" \
        || die "Backup archive does not contain the Home Assistant version file."

    log "Latest backup: ${backup_name}"
    log "Backup checksum: VERIFIED"
    log "Backup metadata: MATCHES RUNNING INSTALLATION"
    log "Preflight completed successfully."
}


pull_test() {
    local latest_version
    local platform
    local target_image
    local image_version
    local image_arch
    local image_os
    local image_id

    log "Starting Home Assistant image pull test."

    preflight

    latest_version="${RESOLVED_TARGET_VERSION}"
    platform="${RESOLVED_TARGET_PLATFORM}"
    target_image="${RESOLVED_TARGET_IMAGE}"

    log "Target version: ${latest_version}"
    log "Target platform: ${platform}"
    log "Pulling exact target image digest."

    docker pull --platform "${platform}" "${target_image}" \
        || die "Failed to pull the target Home Assistant image."

    image_version="$(docker image inspect "${target_image}" \
        --format '{{ index .Config.Labels "org.opencontainers.image.version" }}')" \
        || die "Could not inspect the downloaded image version."

    image_arch="$(docker image inspect "${target_image}" --format '{{.Architecture}}')" \
        || die "Could not inspect the downloaded image architecture."

    image_os="$(docker image inspect "${target_image}" --format '{{.Os}}')" \
        || die "Could not inspect the downloaded image operating system."

    image_id="$(docker image inspect "${target_image}" --format '{{.Id}}')" \
        || die "Could not inspect the downloaded image ID."

    [[ "${image_version}" == "${latest_version}" ]] \
        || die "Downloaded image version label does not match the expected version."

    [[ "${image_arch}" == "arm64" ]] \
        || die "Downloaded image architecture is not ARM64."

    [[ "${image_os}" == "linux" ]] \
        || die "Downloaded image operating system is not Linux."

    [[ -n "${image_id}" ]] \
        || die "Downloaded image ID is empty."

    TARGET_IMAGE="${target_image}"
    TARGET_VERSION="${image_version}"
    TARGET_IMAGE_ID="${image_id}"

    log "Downloaded image version: ${image_version}"
    log "Downloaded image architecture: ${image_arch}"
    log "Downloaded image OS: ${image_os}"
    log "Downloaded image ID: ${image_id}"
    log "Image pull test completed successfully."
}

upgrade() {
    check_no_unfinished_transaction

    log "Starting Home Assistant upgrade."

    log "Creating pre-upgrade backup."
    run_backup_safely \
        || die "Pre-upgrade backup failed."

    log "Checking and pulling the target image."
    pull_test

    log "Creating upgrade transaction."
    create_transaction \
        "${TARGET_IMAGE}" \
        "${TARGET_VERSION}" \
        "${TARGET_IMAGE_ID}"

    trap handle_upgrade_exit EXIT

    update_transaction_state UPGRADING

    log "Updating Home Assistant image configuration."
    set_ha_image "${TARGET_IMAGE}"

    log "Recreating Home Assistant with the target image."
    compose up -d --force-recreate homeassistant \
        || die "Could not recreate Home Assistant with the target image."

    verify_homeassistant_runtime \
        "${TARGET_IMAGE}" \
        "${TARGET_IMAGE_ID}" \
        "${TARGET_VERSION}"

    log "Creating post-upgrade backup."
    run_backup_safely \
        || die "Post-upgrade backup failed."

    update_transaction_state COMMITTED

    log "Home Assistant upgrade completed successfully."
    log "Previous version: ${PREVIOUS_VERSION}"
    log "Installed version: ${TARGET_VERSION}"
    log "Transaction: ${TRANSACTION_DIR}"
}

reconcile() {
    local configured_image
    local current_image
    local current_image_id
    local current_version
    local http_ready=0

    [[ "$(uname -m)" == "aarch64" ]] \
        || die "This reconcile procedure requires an ARM64 host."

    [[ -f "${ENV_FILE}" ]] || die "Home Assistant .env file not found."
    [[ -f "${COMPOSE_FILE}" ]] || die "Home Assistant Compose file not found."
    [[ -d "${HA_CONFIG_DIR}" ]] || die "Home Assistant configuration directory not found."

    docker inspect homeassistant >/dev/null 2>&1 \
        || die "Home Assistant container does not exist."
    [[ "$(docker inspect homeassistant --format '{{.State.Running}}')" == "true" ]] \
        || die "Home Assistant is not running."

    configured_image="$(grep '^HA_IMAGE=' "${ENV_FILE}" | cut -d= -f2-)"
    [[ -n "${configured_image}" ]] || die "HA_IMAGE is missing from .env."

    current_image="$(docker inspect homeassistant --format '{{.Config.Image}}')"
    current_image_id="$(docker inspect homeassistant --format '{{.Image}}')"
    current_version="$(cat "${HA_CONFIG_DIR}/.HA_VERSION" 2>/dev/null || true)"

    [[ "${configured_image}" == "${current_image}" ]] \
        || die "Configured image and running image do not match."

    log "Validating Compose configuration."
    compose config --quiet || die "Home Assistant Compose configuration validation failed."

    log "Creating pre-reconcile backup."
    run_backup_safely || die "Pre-reconcile backup failed; no changes were made."

    log "Recreating Home Assistant with the current configuration."
    compose up -d --force-recreate homeassistant \
        || die "Could not recreate Home Assistant from the current configuration."

    if [[ -n "${current_version}" && "${current_version}" != "unknown" ]]; then
        verify_homeassistant_runtime \
            "${configured_image}" \
            "${current_image_id}" \
            "${current_version}"
    else
        log "Installed version file is unavailable; verifying image and HTTP only."
        for _ in {1..60}; do
            if curl --fail --silent --output /dev/null \
                --proto-default http --max-time 5 localhost:8123/; then
                http_ready=1
                break
            fi
            sleep 5
        done
        (( http_ready == 1 )) \
            || die "Home Assistant did not become HTTP-ready within 5 minutes."
        [[ "$(docker inspect homeassistant --format '{{.State.Running}}')" == "true" ]] \
            || die "Home Assistant container is not running after reconcile."
        [[ "$(docker inspect homeassistant --format '{{.Config.Image}}')" == "${configured_image}" ]] \
            || die "Recreated Home Assistant is not using the configured image."
    fi

    log "Home Assistant reconcile completed successfully."
    log "Image: ${configured_image}"
}

main() {
    local command="${1:-}"
    local host_mode=0
    local target_version=""
    local target_digest=""

    case "${command}" in
        --help|-h)
            usage
            return 0
            ;;
        --check)
            shift
            if [[ "${1:-}" == "--host" ]]; then
                host_mode=1
                shift
            fi
            if [[ "$#" -ne 0 ]]; then
                usage >&2
                exit 2
            fi
            preflight_check "${host_mode}"
            return $?
            ;;
        "")
            usage >&2
            exit 2
            ;;
    esac

    shift

    while [[ "$#" -gt 0 ]]; do
        case "${1}" in
            --target-version)
                [[ "$#" -ge 2 && -n "${2:-}" ]] \
                    || { usage >&2; exit 2; }
                target_version="$2"
                shift 2
                ;;
            --target-digest)
                [[ "$#" -ge 2 && -n "${2:-}" ]] \
                    || { usage >&2; exit 2; }
                target_digest="$2"
                shift 2
                ;;
            *)
                usage >&2
                exit 2
                ;;
        esac
    done

    if [[ -n "${target_version}" || -n "${target_digest}" ]]; then
        case "${command}" in
            preflight|pull-test|upgrade)
                ;;
            *)
                usage >&2
                exit 2
                ;;
        esac

        [[ -n "${target_version}" && -n "${target_digest}" ]] \
            || die "--target-version and --target-digest must be used together."

        validate_pinned_target "${target_version}" "${target_digest}"
        PINNED_TARGET_VERSION="${target_version}"
        PINNED_TARGET_DIGEST="${target_digest}"
    fi

    command -v docker >/dev/null 2>&1 || die "Docker is unavailable."

    case "${command}" in
        status)
            command -v curl >/dev/null 2>&1 || die "curl is unavailable."
            command -v python3 >/dev/null 2>&1 || die "Python 3 is unavailable."
            status
            ;;
        preflight)
            command -v python3 >/dev/null 2>&1 || die "Python 3 is unavailable."
            command -v flock >/dev/null 2>&1 || die "flock is unavailable."
            command -v find >/dev/null 2>&1 || die "find is unavailable."
            command -v sha256sum >/dev/null 2>&1 || die "sha256sum is unavailable."
            command -v tar >/dev/null 2>&1 || die "tar is unavailable."

            mkdir -p "${HOME}/backups/homeassistant"
            chmod 700 "${HOME}/backups/homeassistant"
            mkdir -p "${BACKUP_ROOT}"
            chmod 700 "${BACKUP_ROOT}"

            exec 9>"${LOCK_FILE}"
            flock -w 300 9 \
                || die "Timed out waiting for another Home Assistant upgrade operation."

            preflight
            ;;
        pull-test)
            command -v python3 >/dev/null 2>&1 || die "Python 3 is unavailable."
            command -v flock >/dev/null 2>&1 || die "flock is unavailable."
            command -v find >/dev/null 2>&1 || die "find is unavailable."
            command -v sha256sum >/dev/null 2>&1 || die "sha256sum is unavailable."
            command -v tar >/dev/null 2>&1 || die "tar is unavailable."
            mkdir -p "${HOME}/backups/homeassistant"
            chmod 700 "${HOME}/backups/homeassistant"
            mkdir -p "${BACKUP_ROOT}"
            chmod 700 "${BACKUP_ROOT}"
            exec 9>"${LOCK_FILE}"
            flock -w 300 9 || die "Timed out waiting for another Home Assistant upgrade operation."
            pull_test
            ;;
        upgrade)
            command -v python3 >/dev/null 2>&1 || die "Python 3 is unavailable."
            command -v flock >/dev/null 2>&1 || die "flock is unavailable."
            command -v find >/dev/null 2>&1 || die "find is unavailable."
            command -v sha256sum >/dev/null 2>&1 || die "sha256sum is unavailable."
            command -v tar >/dev/null 2>&1 || die "tar is unavailable."
            command -v curl >/dev/null 2>&1 || die "curl is unavailable."
            command -v sudo >/dev/null 2>&1 || die "sudo is unavailable."

            mkdir -p "${HOME}/backups/homeassistant"
            chmod 700 "${HOME}/backups/homeassistant"
            mkdir -p "${BACKUP_ROOT}"
            chmod 700 "${BACKUP_ROOT}"

            exec 9>"${LOCK_FILE}"
            flock -w 300 9 \
                || die "Timed out waiting for another Home Assistant upgrade operation."

            upgrade
            ;;
        reconcile)
            command -v python3 >/dev/null 2>&1 || die "Python 3 is unavailable."
            command -v flock >/dev/null 2>&1 || die "flock is unavailable."
            command -v find >/dev/null 2>&1 || die "find is unavailable."
            command -v sha256sum >/dev/null 2>&1 || die "sha256sum is unavailable."
            command -v tar >/dev/null 2>&1 || die "tar is unavailable."
            command -v curl >/dev/null 2>&1 || die "curl is unavailable."
            command -v sudo >/dev/null 2>&1 || die "sudo is unavailable."

            mkdir -p "${HOME}/backups/homeassistant"
            chmod 700 "${HOME}/backups/homeassistant"
            mkdir -p "${BACKUP_ROOT}"
            chmod 700 "${BACKUP_ROOT}"

            exec 9>"${LOCK_FILE}"
            flock -w 300 9 \
                || die "Timed out waiting for another Home Assistant operation."

            reconcile
            ;;
        recover)
            command -v python3 >/dev/null 2>&1 || die "Python 3 is unavailable."
            command -v flock >/dev/null 2>&1 || die "flock is unavailable."
            command -v sha256sum >/dev/null 2>&1 || die "sha256sum is unavailable."
            command -v tar >/dev/null 2>&1 || die "tar is unavailable."
            command -v curl >/dev/null 2>&1 || die "curl is unavailable."
            command -v sudo >/dev/null 2>&1 || die "sudo is unavailable."

            mkdir -p "${HOME}/backups/homeassistant"
            chmod 700 "${HOME}/backups/homeassistant"
            mkdir -p "${BACKUP_ROOT}"
            chmod 700 "${BACKUP_ROOT}"

            exec 9>"${LOCK_FILE}"
            flock -w 300 9 \
                || die "Timed out waiting for another Home Assistant upgrade operation."

            recover
            ;;
        backup)
            command -v flock >/dev/null 2>&1 || die "flock is unavailable."
            command -v tar >/dev/null 2>&1 || die "tar is unavailable."
            command -v sha256sum >/dev/null 2>&1 || die "sha256sum is unavailable."
            command -v curl >/dev/null 2>&1 || die "curl is unavailable."
            command -v sudo >/dev/null 2>&1 || die "sudo is unavailable."

            mkdir -p "${HOME}/backups/homeassistant"
            chmod 700 "${HOME}/backups/homeassistant"
            mkdir -p "${BACKUP_ROOT}"
            chmod 700 "${BACKUP_ROOT}"

            exec 9>"${LOCK_FILE}"
            flock -w 300 9 \
                || die "Timed out waiting for another Home Assistant upgrade operation."

            trap cleanup EXIT
            backup
            ;;
        *)
            usage >&2
            exit 2
            ;;
    esac
}

handle_upgrade_exit() {
    local exit_code=$?

    trap - EXIT

    if (( UPGRADE_EXIT_HANDLER_ACTIVE )); then
        exit "${exit_code}"
    fi

    UPGRADE_EXIT_HANDLER_ACTIVE=1

    if [[ -n "${TRANSACTION_RECORD}" && -f "${TRANSACTION_RECORD}" ]]; then
        if ! ( load_transaction ); then
            log "ERROR: Could not validate transaction during exit handling."
            log "Transaction requires manual recovery."
            exit 1
        fi

        TRANSACTION_STATE="$(sed -n 's/^state=//p' "${TRANSACTION_RECORD}")"
    fi

    case "${TRANSACTION_STATE}" in
        UPGRADING|ROLLING_BACK)
            log "Upgrade did not complete. Starting automatic rollback."

            if ( rollback_transaction ); then
                log "Automatic rollback completed successfully."

                if (( exit_code == 0 )); then
                    exit_code=1
                fi
            else
                log "ERROR: Automatic rollback failed."
                log "Transaction requires manual recovery."
                exit_code=1
            fi
            ;;
    esac

    exit "${exit_code}"
}

main "$@"
