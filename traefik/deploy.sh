#!/usr/bin/env bash
#
# Traefik deploy entry point.
#
# The Traefik upgrade and backup implementation lives with the Meal_Project
# helper because both stacks share the traefik_public network and certificate
# storage. This wrapper keeps the converge path and documentation explicit:
#
#   ./traefik/deploy.sh --reconcile --yes
#   ./traefik/deploy.sh v3.8.0 --yes
#   ./traefik/deploy.sh --check [--host]
#
# See meal_project/compose/deploy.sh --help for the full option list.

set -Eeuo pipefail

readonly SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
readonly MEAL_DEPLOY="${SCRIPT_DIR}/../meal_project/compose/deploy.sh"

[[ -x "${MEAL_DEPLOY}" ]] \
    || { printf 'ERROR: %s is not executable\n' "${MEAL_DEPLOY}" >&2; exit 1; }

# --check, --help, and --host belong to the shared preflight/help path. Every
# other argument selects the Traefik mode.
case "${1:-}" in
    --check|--host|--help|-h)
        exec "${MEAL_DEPLOY}" "$@"
        ;;
    *)
        exec "${MEAL_DEPLOY}" --traefik "$@"
        ;;
esac
