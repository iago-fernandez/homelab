#!/usr/bin/env bash
set -euo pipefail

LEVEL="${1:-INFO}"
TITLE="${2:-Homelab Notification}"
MESSAGE="${3:-}"
ENV_FILE="${HOMELAB_NOTIFY_ENV:-/etc/homelab-notify.env}"

# Exit cleanly if notifications are not configured on this host
if [[ ! -f "$ENV_FILE" ]]; then
    exit 0
fi

set -a
# shellcheck source=/dev/null
source "$ENV_FILE"
set +a

if [[ -z "${TELEGRAM_BOT_TOKEN:-}" || -z "${TELEGRAM_CHAT_ID:-}" ]]; then
    exit 0
fi

SILENT="false"
if [[ "$LEVEL" == "INFO" ]]; then
    SILENT="true"
fi

HOSTNAME_STR="$(hostname)"
TEXT="[${LEVEL}] ${TITLE}
Host: ${HOSTNAME_STR}
${MESSAGE}"

curl -fsS --max-time 10 \
    -X POST "https://api.telegram.org/bot${TELEGRAM_BOT_TOKEN}/sendMessage" \
    --data-urlencode "chat_id=${TELEGRAM_CHAT_ID}" \
    --data-urlencode "text=${TEXT}" \
    -d "disable_notification=${SILENT}" \
    >/dev/null
