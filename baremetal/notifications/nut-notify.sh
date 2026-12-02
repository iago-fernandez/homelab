#!/usr/bin/env bash
set -euo pipefail

EVENT="${NOTIFYTYPE:-UNKNOWN}"
DETAIL="${1:-UPS event received: $EVENT}"
NOTIFY_BIN="/usr/local/sbin/notify-telegram.sh"

if [[ ! -x "$NOTIFY_BIN" ]]; then
    exit 0
fi

case "$EVENT" in
    ONBATT|LOWBATT|FSD|COMMBAD|NOCOMM)
        LEVEL="CRITICAL"
        ;;
    REPLBATT)
        LEVEL="WARNING"
        ;;
    ONLINE|COMMOK)
        LEVEL="INFO"
        ;;
    *)
        LEVEL="INFO"
        ;;
esac

"$NOTIFY_BIN" "$LEVEL" "UPS Event ($EVENT)" "$DETAIL"
