#!/usr/bin/env bash
set -euo pipefail

ENV_FILE="${1:-/etc/homelab-notify.env}"
NOTIFY_BIN="/usr/local/sbin/notify-telegram.sh"

if [[ ! -f "$ENV_FILE" || ! -x "$NOTIFY_BIN" ]]; then
    exit 0
fi

set -a
# shellcheck source=/dev/null
source "$ENV_FILE"
set +a

MAX_DAYS="${OFFSITE_MAX_AGE_DAYS:-14}"
MARKER="${OFFSITE_MARKER_FILE:-}"

if [[ -z "$MARKER" ]]; then
    exit 0
fi

if [[ ! -f "$MARKER" ]]; then
    "$NOTIFY_BIN" "WARNING" "Off-site Backup Reminder" "No off-site Windows pull backup has been recorded yet. Run Backup Homelab when the desktop PC is on."
    exit 0
fi

NOW_TS="$(date +%s)"
LAST_TS="$(stat -c %Y "$MARKER")"
AGE_DAYS="$(( (NOW_TS - LAST_TS) / 86400 ))"

if (( AGE_DAYS >= MAX_DAYS )); then
    "$NOTIFY_BIN" "WARNING" "Off-site Backup Reminder" "Last Windows pull backup was ${AGE_DAYS} days ago (threshold: ${MAX_DAYS} days). Run Backup Homelab when convenient."
fi
