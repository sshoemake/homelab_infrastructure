#!/usr/bin/env bash
#
# Local validation for the homelab infrastructure repository.
#
# Runs only read-only checks; it never pulls images, changes containers, or
# modifies repository files.
#
# Usage:
#   ./scripts/check.sh                 Validate the working tree
#   ./scripts/check.sh --staged        Validate staged changes (pre-commit)
#   ./scripts/check.sh --host          Also require host-only .env files
#   ./scripts/check.sh --strict        Treat warnings and missing tools as errors
#   ./scripts/check.sh --no-shellcheck Skip ShellCheck
#   ./scripts/check.sh --no-preflight  Skip deploy script --check runs
#   ./scripts/check.sh --verbose       Show every checked file
#   ./scripts/check.sh --help          Show this help

set -Eeuo pipefail

readonly SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
readonly REPO_ROOT="$(cd -- "${SCRIPT_DIR}/.." && pwd)"

STAGED=0
HOST_MODE=0
STRICT=0
RUN_SHELLCHECK=1
RUN_PREFLIGHT=1
VERBOSE=0

FAILURES=0
WARNINGS=0

log()  { printf '%s\n' "$*"; }
ok()   { printf '  ok   %s\n' "$*"; }
skip() { printf '  skip %s\n' "$*"; }
warn() {
    printf '  warn %s\n' "$*" >&2
    WARNINGS=$((WARNINGS + 1))
}
fail() {
    printf '  FAIL %s\n' "$*" >&2
    FAILURES=$((FAILURES + 1))
}
section() { printf '\n== %s ==\n' "$*"; }
die() {
    printf 'ERROR: %s\n' "$*" >&2
    exit 1
}

usage() {
    cat <<'USAGE'
Usage:
  ./scripts/check.sh                 Validate the working tree
  ./scripts/check.sh --staged        Validate staged changes (pre-commit)
  ./scripts/check.sh --host          Also require host-only .env files
  ./scripts/check.sh --strict        Treat warnings and missing tools as errors
  ./scripts/check.sh --no-shellcheck Skip ShellCheck
  ./scripts/check.sh --no-preflight  Skip deploy script --check runs
  ./scripts/check.sh --verbose       Show every checked file
  ./scripts/check.sh --help          Show this help

Checks:
  - bash -n on every shell script
  - ShellCheck (-S warning) when installed
  - Python syntax via ast.parse (no __pycache__ written)
  - git whitespace/conflict-marker check
  - executable bit on tracked shell scripts
  - no tracked secrets, and expected host .env paths are ignored
  - each deploy script's --check mode (repo paths; --host adds local .env)
  - the auto-update orchestrator's --check mode
  - the release deploy poller's --check mode
  - ansible-playbook --syntax-check on the playbooks when Ansible is installed

ShellCheck is optional locally. Install it with `brew install shellcheck` or
`apt install shellcheck`; use --strict to make a missing tool or any warning
fatal.
USAGE
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        --staged)       STAGED=1 ;;
        --host)         HOST_MODE=1 ;;
        --strict)       STRICT=1 ;;
        --no-shellcheck) RUN_SHELLCHECK=0 ;;
        --no-preflight) RUN_PREFLIGHT=0 ;;
        --verbose|-v)   VERBOSE=1 ;;
        --help|-h)      usage; exit 0 ;;
        *)              die "Unknown option: $1. Run --help for usage." ;;
    esac
    shift
done

cd -- "${REPO_ROOT}" || die "Could not enter repository root: ${REPO_ROOT}"

git rev-parse --is-inside-work-tree >/dev/null 2>&1 \
    || die "Not inside a Git working tree: ${REPO_ROOT}"

# List files of a matching pattern. In --staged mode, restrict to added or
# modified files in the index so the pre-commit hook ignores unrelated WIP.
list_files() {
    local pattern="$1"
    if [[ "${STAGED}" == "1" ]]; then
        git diff --cached --name-only --diff-filter=ACMR -z -- "${pattern}"
    else
        git ls-files -z --cached --others --exclude-standard -- "${pattern}"
    fi
}

check_bash_syntax() {
    local file err count=0 failed=0

    section "Bash syntax"
    while IFS= read -r -d '' file; do
        count=$((count + 1))
        if err="$(bash -n "${file}" 2>&1)"; then
            if [[ "${VERBOSE}" == "1" ]]; then
                ok "${file}"
            fi
        else
            fail "bash -n ${file}"
            printf '%s\n' "${err}" >&2
            failed=$((failed + 1))
        fi
    done < <(list_files '*.sh')

    if [[ "${count}" -eq 0 && "${STAGED}" == "1" ]]; then
        skip "no staged shell scripts"
    elif [[ "${failed}" -eq 0 ]]; then
        ok "${count} shell script(s)"
    fi
}

check_shellcheck() {
    local file err count=0 failed=0

    section "ShellCheck"
    if [[ "${RUN_SHELLCHECK}" == "0" ]]; then
        skip "disabled by --no-shellcheck"
        return 0
    fi

    if ! command -v shellcheck >/dev/null 2>&1; then
        if [[ "${STRICT}" == "1" ]]; then
            fail "shellcheck is not installed (required by --strict)"
        else
            warn "shellcheck is not installed; install with 'brew install shellcheck' or 'apt install shellcheck'"
        fi
        return 0
    fi

    while IFS= read -r -d '' file; do
        count=$((count + 1))
        if err="$(shellcheck -S warning -x "${file}" 2>&1)"; then
            if [[ "${VERBOSE}" == "1" ]]; then
                ok "${file}"
            fi
        else
            fail "shellcheck ${file}"
            printf '%s\n' "${err}" >&2
            failed=$((failed + 1))
        fi
    done < <(list_files '*.sh')

    if [[ "${count}" -eq 0 && "${STAGED}" == "1" ]]; then
        skip "no staged shell scripts"
    elif [[ "${failed}" -eq 0 ]]; then
        ok "${count} shell script(s)"
    fi
}

check_python_syntax() {
    local file out count=0
    local -a files=()

    section "Python syntax"
    while IFS= read -r -d '' file; do
        files+=("${file}")
        count=$((count + 1))
    done < <(list_files '*.py')

    if [[ "${count}" -eq 0 ]]; then
        if [[ "${STAGED}" == "1" ]]; then
            skip "no staged Python files"
        else
            skip "no Python files"
        fi
        return 0
    fi

    if ! command -v python3 >/dev/null 2>&1; then
        fail "python3 is not installed"
        return 0
    fi

    if out="$(python3 - "${files[@]}" <<'PYTHON' 2>&1
import ast
import sys

failed = False
for path in sys.argv[1:]:
    try:
        with open(path, encoding="utf-8") as handle:
            ast.parse(handle.read(), filename=path)
    except (OSError, SyntaxError) as exc:
        failed = True
        if isinstance(exc, SyntaxError):
            print(f"{path}:{exc.lineno}: {exc.msg}", file=sys.stderr)
        else:
            print(f"{path}: {exc}", file=sys.stderr)

sys.exit(1 if failed else 0)
PYTHON
    )"; then
        ok "${count} Python file(s)"
        if [[ "${VERBOSE}" == "1" && -n "${out}" ]]; then
            printf '%s\n' "${out}"
        fi
    else
        fail "Python syntax"
        printf '%s\n' "${out}" >&2
    fi
}

check_whitespace() {
    local out

    section "Whitespace and conflict markers"
    if [[ "${STAGED}" == "1" ]]; then
        if out="$(git diff --cached --check 2>&1)"; then
            ok "staged diff"
        else
            fail "git diff --cached --check"
            printf '%s\n' "${out}" >&2
        fi
        return 0
    fi

    if out="$(git diff --check 2>&1)"; then
        ok "working tree diff"
    else
        fail "git diff --check"
        printf '%s\n' "${out}" >&2
    fi

    if out="$(git diff --cached --check 2>&1)"; then
        ok "staged diff"
    else
        fail "git diff --cached --check"
        printf '%s\n' "${out}" >&2
    fi
}

check_exec_bits() {
    local bad=""

    section "Executable bits"
    bad="$(git ls-files -s -- '*.sh' | awk '$1 != "100755"')"
    if [[ -z "${bad}" ]]; then
        ok "tracked shell scripts are executable"
    else
        fail "tracked shell scripts without the executable bit"
        printf '%s\n' "${bad}" >&2
    fi
}

check_env_hygiene() {
    local bad="" path

    section "Environment files"
    bad="$(git ls-files | grep -E '(^|/)\.env($|\.)|\.env$' | grep -vE '\.env\.example$' || true)"
    if [[ -z "${bad}" ]]; then
        ok "no environment files are tracked"
    else
        fail "tracked environment files must not be committed"
        printf '%s\n' "${bad}" >&2
    fi

    for path in \
        portainer/compose/.env \
        meal_project/compose/.env.prod \
        traefik/.env \
        homeassistant/compose/.env
    do
        if git check-ignore --no-index -q -- "${path}"; then
            ok "${path} is ignored"
        else
            fail "${path} is not ignored by Git"
        fi
    done
}

check_preflight() {
    local script out count=0 failed=0
    local -a args=()

    section "Deploy script preflight"
    if [[ "${RUN_PREFLIGHT}" == "0" ]]; then
        skip "disabled by --no-preflight"
        return 0
    fi

    args=(--check)
    if [[ "${HOST_MODE}" == "1" ]]; then
        args+=(--host)
    fi

    for script in \
        portainer/deploy.sh \
        meal_project/compose/deploy.sh \
        traefik/deploy.sh \
        homeassistant/deploy.sh
    do
        count=$((count + 1))
        if [[ ! -f "${script}" ]]; then
            fail "missing deploy script: ${script}"
            failed=$((failed + 1))
            continue
        fi

        if out="$(bash "${script}" "${args[@]}" 2>&1)"; then
            if [[ "${VERBOSE}" == "1" ]]; then
                ok "${script}"
                printf '%s\n' "${out}"
            fi
        else
            fail "${script} --check"
            printf '%s\n' "${out}" >&2
            failed=$((failed + 1))
        fi
    done

    if [[ "${failed}" -eq 0 ]]; then
        ok "${count} deploy script(s)"
    fi
}

check_auto_update_preflight() {
    local out

    section "Auto-update preflight"
    if [[ "${RUN_PREFLIGHT}" == "0" ]]; then
        skip "disabled by --no-preflight"
        return 0
    fi

    if [[ ! -f auto-update/auto-update.sh ]]; then
        fail "missing auto-update/auto-update.sh"
        return 0
    fi

    if out="$(bash auto-update/auto-update.sh --check 2>&1)"; then
        if [[ "${VERBOSE}" == "1" ]]; then
            ok "auto-update/auto-update.sh"
            printf '%s\n' "${out}"
        else
            ok "auto-update configuration"
        fi
    else
        fail "auto-update/auto-update.sh --check"
        printf '%s\n' "${out}" >&2
    fi
}

check_deploy_preflight() {
    local out

    section "Release deploy preflight"
    if [[ "${RUN_PREFLIGHT}" == "0" ]]; then
        skip "disabled by --no-preflight"
        return 0
    fi

    if [[ ! -f deploy/poll.sh ]]; then
        fail "missing deploy/poll.sh"
        return 0
    fi

    if out="$(bash deploy/poll.sh --check 2>&1)"; then
        if [[ "${VERBOSE}" == "1" ]]; then
            ok "deploy/poll.sh"
            printf '%s\n' "${out}"
        else
            ok "release deploy configuration"
        fi
    else
        fail "deploy/poll.sh --check"
        printf '%s\n' "${out}" >&2
    fi

    if [[ "${STAGED}" == "1" && ! -f deploy/converge.sh ]]; then
        skip "converge checker not present in staged tree"
        return 0
    fi

    if [[ ! -f deploy/converge.sh ]]; then
        fail "missing deploy/converge.sh"
        return 0
    fi

    if out="$(bash deploy/converge.sh --check 2>&1)"; then
        if [[ "${VERBOSE}" == "1" ]]; then
            ok "deploy/converge.sh"
            printf '%s\n' "${out}"
        else
            ok "infrastructure converge configuration"
        fi
    else
        fail "deploy/converge.sh --check"
        printf '%s\n' "${out}" >&2
    fi

    if [[ -f deploy/install.sh ]]; then
        if out="$(bash deploy/install.sh --check 2>&1)"; then
            if [[ "${VERBOSE}" == "1" ]]; then
                ok "deploy/install.sh"
                printf '%s\n' "${out}"
            else
                ok "release deploy installer"
            fi
        else
            fail "deploy/install.sh --check"
            printf '%s\n' "${out}" >&2
        fi
    else
        fail "missing deploy/install.sh"
    fi
}

check_ansible_syntax() {
    local out playbook failed=0
    local -a playbooks=(site.yml update-os.yml bootstrap.yml)

    section "Ansible syntax"
    if [[ ! -d ansible ]]; then
        skip "no ansible directory"
        return 0
    fi

    if [[ "${STAGED}" == "1" ]] \
        && [[ -z "$(git diff --cached --name-only --diff-filter=ACMR -- \
            'ansible/*.yml' 'ansible/**/*.yml' 'ansible/legacy/*.yml')" ]]; then
        skip "no staged Ansible playbooks"
        return 0
    fi

    if ! command -v ansible-playbook >/dev/null 2>&1; then
        skip "ansible-playbook is not installed"
        return 0
    fi

    # Legacy playbooks require optional collections and are not scheduled.
    # Check them only when present and collections are installed.
    local collections=""
    if command -v ansible-galaxy >/dev/null 2>&1; then
        collections="$(ansible-galaxy collection list 2>/dev/null || true)"
    fi

    if [[ "${collections}" == *devsec.hardening* \
        && "${collections}" == *community.docker* ]]; then
        for playbook in \
            legacy/hardening-os-ssh.yml \
            legacy/install-docker.yml \
            legacy/install-docker-v2.yml \
            legacy/install-portainer.yml \
            legacy/install_apache.yml \
            legacy/remove_apache.yml
        do
            [[ -f "ansible/${playbook}" ]] && playbooks+=("${playbook}")
        done
    else
        note "legacy collections not installed; skipping ansible/legacy playbooks"
    fi

    for playbook in "${playbooks[@]}"; do
        if [[ ! -f "ansible/${playbook}" ]]; then
            fail "missing ansible/${playbook}"
            failed=$((failed + 1))
            continue
        fi

        if out="$(cd ansible && ANSIBLE_CONFIG=ansible.cfg \
            ansible-playbook --syntax-check "${playbook}" 2>&1)"; then
            if [[ "${VERBOSE}" == "1" ]]; then
                ok "ansible/${playbook}"
            fi
        else
            fail "ansible-playbook --syntax-check ${playbook}"
            failed=$((failed + 1))
            printf '%s\n' "${out}" >&2
        fi
    done

    if [[ "${failed}" -eq 0 ]]; then
        ok "${#playbooks[@]} playbook(s)"
    fi
}

check_bash_syntax
check_shellcheck
check_python_syntax
check_whitespace
check_exec_bits
check_env_hygiene
check_preflight
check_auto_update_preflight
check_deploy_preflight
check_ansible_syntax

printf '\n'
if [[ "${FAILURES}" -eq 0 && "${STRICT}" == "1" && "${WARNINGS}" -gt 0 ]]; then
    printf 'Validation failed in --strict mode: %s warning(s).\n' "${WARNINGS}" >&2
    exit 1
fi

if [[ "${FAILURES}" -eq 0 ]]; then
    if [[ "${WARNINGS}" -gt 0 ]]; then
        printf 'Validation passed with %s warning(s).\n' "${WARNINGS}"
    else
        printf 'Validation passed.\n'
    fi
    exit 0
fi

printf 'Validation failed: %s error(s), %s warning(s).\n' "${FAILURES}" "${WARNINGS}" >&2
exit 1
