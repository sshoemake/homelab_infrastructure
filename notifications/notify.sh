#!/usr/bin/env bash
#
# Send infrastructure email notifications.
#
# Usage:
#   notify.sh success "Subject" "Message"
#   notify.sh failure "Subject" "Message"
#   notify.sh success "Subject" "Plain text" "/path/to/report.html"
#
# Without an HTML file, a styled HTML body is generated from the plain message.
# Both bodies are sent as multipart/alternative, so text-only clients still get
# a readable message.
#
# Configuration:
#   NOTIFY_TO, MSMTP_ACCOUNT, and SMTP_PROVIDER are read from
#   config/homelab.env when present (override with HOMELAB_CONFIG_FILE).
#   Explicit environment variables always take precedence.
#

set -Eeuo pipefail

readonly SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
readonly REPO_ROOT="$(cd -- "${SCRIPT_DIR}/.." && pwd)"
readonly CANONICAL_CONFIG="${HOMELAB_CONFIG_FILE:-${REPO_ROOT}/config/homelab.env}"

# --------------------------------------------------
# Configuration
# --------------------------------------------------

# Load defaults from the canonical local config without sourcing arbitrary code.
# Explicit environment variables always win.
load_config_defaults() {
    local file="$1" line key value

    [[ -r "$file" ]] || return 0

    while IFS= read -r line || [[ -n "$line" ]]; do
        line="${line#"${line%%[![:space:]]*}"}"
        line="${line%"${line##*[![:space:]]}"}"
        [[ -z "$line" || "$line" == \#* ]] && continue
        line="${line#export }"
        [[ "$line" == *=* ]] || continue

        key="${line%%=*}"
        value="${line#*=}"
        key="${key//[[:space:]]/}"

        case "$key" in
            NOTIFY_TO|MSMTP_ACCOUNT|SMTP_PROVIDER) ;;
            *) continue ;;
        esac

        [[ "${!key+x}" == "x" ]] && continue

        value="${value#"${value%%[![:space:]]*}"}"
        value="${value%"${value##*[![:space:]]}"}"
        if [[ ${#value} -ge 2 && ( ("${value:0:1}" == '"' && "${value: -1}" == '"') || ("${value:0:1}" == "'" && "${value: -1}" == "'") ) ]]; then
            value="${value:1:${#value}-2}"
        fi
        [[ -n "$value" ]] && printf -v "$key" '%s' "$value"
    done < "$file"
}

load_config_defaults "$CANONICAL_CONFIG"

NOTIFY_TO="${NOTIFY_TO:-sshoemake@centurylink.net}"
MSMTP_ACCOUNT="${MSMTP_ACCOUNT:-${SMTP_PROVIDER:-gmail}}"
MSMTP_BIN="${MSMTP_BIN:-/usr/bin/msmtp}"

LOG_DIR="${HOME}/.local/state/homelab"
LOG_FILE="${LOG_DIR}/notifications.log"

# --------------------------------------------------
# Functions
# --------------------------------------------------

log() {
    printf '[%s] %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*" \
        >> "$LOG_FILE"
}

usage() {
    echo "Usage: $0 <success|failure> <subject> <message> [html_file]" >&2
    exit 2
}

html_escape() {
    sed -e 's/&/\&amp;/g' \
        -e 's/</\&lt;/g' \
        -e 's/>/\&gt;/g' \
        -e 's/"/\&quot;/g' \
        -e "s/'/\&#39;/g"
}

render_html() {
    local status="$1" subject="$2" message="$3" host="$4" timestamp="$5"
    local color label subject_html message_html host_html timestamp_html

    case "$status" in
        success)
            color="#1a7f37"
            label="SUCCESS"
            ;;
        failure)
            color="#cf222e"
            label="FAILURE"
            ;;
    esac

    subject_html="$(printf '%s' "$subject" | html_escape)"
    message_html="$(printf '%s' "$message" | html_escape)"
    host_html="$(printf '%s' "$host" | html_escape)"
    timestamp_html="$(printf '%s' "$timestamp" | html_escape)"

    cat <<EOF
<!DOCTYPE html>
<html lang="en">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1.0">
<title>${subject_html}</title>
</head>
<body style="margin:0;padding:0;background-color:#f6f8fa;font-family:-apple-system,BlinkMacSystemFont,'Segoe UI',Helvetica,Arial,sans-serif;color:#1f2328;">
  <table role="presentation" width="100%" cellpadding="0" cellspacing="0" style="background-color:#f6f8fa;padding:24px 12px;">
    <tr>
      <td align="center">
        <table role="presentation" width="100%" cellpadding="0" cellspacing="0" style="max-width:640px;background-color:#ffffff;border:1px solid #d0d7de;border-radius:12px;overflow:hidden;">
          <tr>
            <td style="background-color:#24292f;padding:22px 24px;color:#ffffff;">
              <div style="font-size:11px;font-weight:600;letter-spacing:0.12em;text-transform:uppercase;color:#8b949e;">Homelab Notification</div>
              <div style="margin-top:6px;font-size:22px;font-weight:600;line-height:1.3;">${subject_html}</div>
            </td>
          </tr>
          <tr>
            <td style="padding:24px;">
              <span style="display:inline-block;padding:4px 10px;border-radius:999px;background-color:${color};color:#ffffff;font-size:11px;font-weight:700;letter-spacing:0.08em;">${label}</span>
              <table role="presentation" cellpadding="0" cellspacing="0" style="width:100%;margin-top:18px;font-size:13px;color:#57606a;">
                <tr>
                  <td style="width:70px;padding:4px 0;">Host</td>
                  <td style="padding:4px 0;color:#1f2328;font-weight:600;">${host_html}</td>
                </tr>
                <tr>
                  <td style="padding:4px 0;">Time</td>
                  <td style="padding:4px 0;color:#1f2328;font-weight:600;">${timestamp_html}</td>
                </tr>
              </table>
              <div style="margin-top:20px;padding:16px 18px;background-color:#f6f8fa;border:1px solid #d0d7de;border-left:4px solid ${color};border-radius:8px;font-size:14px;line-height:1.6;white-space:pre-wrap;word-break:break-word;">${message_html}</div>
            </td>
          </tr>
          <tr>
            <td style="padding:14px 24px;border-top:1px solid #d0d7de;background-color:#f6f8fa;color:#57606a;font-size:12px;">Sent by homelab_infrastructure on ${host_html}</td>
          </tr>
        </table>
      </td>
    </tr>
  </table>
</body>
</html>
EOF
}

# --------------------------------------------------
# Validate arguments
# --------------------------------------------------

[[ $# -eq 3 || $# -eq 4 ]] || usage

STATUS="$1"
SUBJECT="$2"
MESSAGE="$3"
HTML_FILE="${4:-}"

case "$STATUS" in
    success|failure)
        ;;
    *)
        usage
        ;;
esac

[[ -n "$SUBJECT" && -n "$MESSAGE" && -n "$NOTIFY_TO" ]] || usage

if [[ -n "$HTML_FILE" && ! -r "$HTML_FILE" ]]; then
    echo "HTML report is not readable: $HTML_FILE" >&2
    exit 2
fi

# Prevent email header injection.
case "$SUBJECT$NOTIFY_TO" in
    *$'\n'*|*$'\r'*)
        echo "Invalid newline in email header." >&2
        exit 2
        ;;
esac

# --------------------------------------------------
# Prepare logging
# --------------------------------------------------

umask 077
mkdir -p "$LOG_DIR"

if [[ ! -x "$MSMTP_BIN" ]]; then
    log "ERROR: msmtp executable not found: $MSMTP_BIN"
    exit 1
fi

# --------------------------------------------------
# Build and send email
# --------------------------------------------------

HOST="$(hostname)"
TIMESTAMP="$(date '+%Y-%m-%d %H:%M:%S %Z')"
EMAIL_SUBJECT="[$STATUS] $SUBJECT"
BOUNDARY="=_homelab_$$_$(date +%s)"

PLAIN_BODY="Infrastructure Notification
Host: ${HOST}
Time: ${TIMESTAMP}
Status: ${STATUS}

${MESSAGE}"

if {
    printf 'To: %s\n' "$NOTIFY_TO"
    printf 'Subject: %s\n' "$EMAIL_SUBJECT"
    printf 'Date: %s\n' "$(date -R)"

    printf 'MIME-Version: 1.0\n'
    printf 'Content-Type: multipart/alternative; boundary="%s"\n' "$BOUNDARY"
    printf '\n'

    printf '%s\n' "--$BOUNDARY"
    printf 'Content-Type: text/plain; charset=UTF-8\n'
    printf 'Content-Transfer-Encoding: 8bit\n'
    printf '\n'
    printf '%s\n' "$PLAIN_BODY"

    printf '\n%s\n' "--$BOUNDARY"
    printf 'Content-Type: text/html; charset=UTF-8\n'
    printf 'Content-Transfer-Encoding: 8bit\n'
    printf '\n'

    if [[ -n "$HTML_FILE" ]]; then
        cat "$HTML_FILE"
    else
        render_html "$STATUS" "$SUBJECT" "$MESSAGE" "$HOST" "$TIMESTAMP"
    fi

    printf '\n%s--\n' "--$BOUNDARY"
} | "$MSMTP_BIN" -a "$MSMTP_ACCOUNT" -t 2>>"$LOG_FILE"; then

    log "SUCCESS: Email delivered to $NOTIFY_TO: $EMAIL_SUBJECT"
else
    RC=$?
    log "ERROR: Email delivery failed (exit code $RC): $EMAIL_SUBJECT"
    exit "$RC"
fi
