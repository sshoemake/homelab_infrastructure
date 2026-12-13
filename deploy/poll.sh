#!/usr/bin/env bash
#
# Release-driven deployment poller wrapper.
#
# Cron runs this every two minutes. It exits quietly when there is nothing to do
# and exits non-zero only when a deploy attempt failed. See deploy/README.md.
#

set -Eeuo pipefail

readonly SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"

# Cron provides a minimal environment. Keep paths predictable for git, Docker,
# flock, curl, and msmtp.
export PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin:${PATH:-}"
umask 077

exec python3 "${SCRIPT_DIR}/poll.py" "$@"
