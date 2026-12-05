#!/usr/bin/env bash
set -euo pipefail

ENV_FILE="${1:-/etc/homelab-notify.env}"
NOTIFY_BIN="${HOMELAB_NOTIFY_BIN:-/usr/local/sbin/notify-telegram.sh}"

if [[ ! -f "$ENV_FILE" || ! -x "$NOTIFY_BIN" ]]; then
    exit 0
fi

if ! command -v lpstat >/dev/null 2>&1 || ! command -v ipptool >/dev/null 2>&1; then
    exit 0
fi

set -a
# shellcheck source=/dev/null
source "$ENV_FILE"
set +a

WARN_PERCENT="${PRINTER_WARN_PERCENT:-15}"
CRIT_PERCENT="${PRINTER_CRIT_PERCENT:-5}"
REPEAT_DAYS="${PRINTER_ALERT_REPEAT_DAYS:-7}"
STATE_DIR="${PRINTER_STATE_DIR:-/var/lib/homelab/printer-alerts}"
REPEAT_SECONDS="$(( REPEAT_DAYS * 86400 ))"
NOW_TS="$(date +%s)"

sanitize_key() {
    printf '%s' "$1" | tr -cs 'A-Za-z0-9._-' '_'
}

extract_attr() {
    local output="$1"
    local attr="$2"
    printf '%s\n' "$output" | awk -v key="$attr" '
        $1 == key {
            pos = index($0, " = ")
            if (pos > 0) {
                print substr($0, pos + 3)
                exit
            }
        }
    '
}

should_notify() {
    local state_file="$1"
    if [[ ! -f "$state_file" ]]; then
        return 0
    fi
    local last_ts
    last_ts="$(stat -c %Y "$state_file")"
    (( NOW_TS - last_ts >= REPEAT_SECONDS ))
}

record_and_notify() {
    local level="$1"
    local printer="$2"
    local key="$3"
    local message="$4"
    local state_file="${STATE_DIR}/$(sanitize_key "${printer}__${key}__${level}")"

    if should_notify "$state_file"; then
        mkdir -p "$STATE_DIR"
        "$NOTIFY_BIN" "$level" "Printer Alert (${printer})" "$message"
        touch "$state_file"
    fi
}

clear_alert_keys() {
    local printer="$1"
    local key="$2"
    local level="${3:-}"
    if [[ -n "$level" ]]; then
        rm -f "${STATE_DIR}/$(sanitize_key "${printer}__${key}__${level}")" 2>/dev/null || true
    else
        local prefix="${STATE_DIR}/$(sanitize_key "${printer}__${key}__")"
        rm -f "${prefix}"* 2>/dev/null || true
    fi
}

query_printer_attrs() {
    local printer="$1"
    local uri="$2"
    local output=""

    # Query IPP-capable network printers directly when online so USB/direct-WiFi jobs stay fresh
    if [[ "$uri" == ipp://* || "$uri" == ipps://* ]]; then
        output="$(ipptool -T 3 -tv "$uri" get-printer-attributes.test 2>/dev/null || true)"
        if grep -qE '^[[:space:]]+(marker-levels|printer-state-reasons)[[:space:]]' <<<"$output"; then
            printf '%s\n' "$output"
            return 0
        fi
    fi

    # Fall back to CUPS cached attributes when the printer is powered off or uses raw socket/USB
    ipptool -T 3 -tv "ipp://localhost:631/printers/${printer}" get-printer-attributes.test 2>/dev/null || true
}

while IFS= read -r line; do
    [[ "$line" =~ ^device\ for\ ([^:]+):\ (.+)$ ]] || continue
    PRINTER="${BASH_REMATCH[1]}"
    URI="${BASH_REMATCH[2]}"

    ATTRS="$(query_printer_attrs "$PRINTER" "$URI")"
    [[ -n "$ATTRS" ]] || continue

    NAMES_RAW="$(extract_attr "$ATTRS" "marker-names")"
    LEVELS_RAW="$(extract_attr "$ATTRS" "marker-levels")"
    REASONS_RAW="$(extract_attr "$ATTRS" "printer-state-reasons")"

    if [[ -n "$NAMES_RAW" && -n "$LEVELS_RAW" ]]; then
        IFS=',' read -r -a NAMES <<<"$NAMES_RAW"
        IFS=',' read -r -a LEVELS <<<"$LEVELS_RAW"

        for i in "${!LEVELS[@]}"; do
            level="${LEVELS[$i]// /}"
            name="${NAMES[$i]:-Supply $((i + 1))}"
            [[ "$level" =~ ^[0-9]+$ ]] || continue

            if (( level <= CRIT_PERCENT )); then
                record_and_notify "CRITICAL" "$PRINTER" "marker_${name}" "${name} is critically low (${level}%)."
            elif (( level <= WARN_PERCENT )); then
                clear_alert_keys "$PRINTER" "marker_${name}" "CRITICAL"
                record_and_notify "WARNING" "$PRINTER" "marker_${name}" "${name} is running low (${level}%)."
            else
                clear_alert_keys "$PRINTER" "marker_${name}"
            fi
        done
    fi

    declare -A ACTIVE_REASONS=()
    if [[ -n "$REASONS_RAW" && "$REASONS_RAW" != "none" ]]; then
        IFS=',' read -r -a REASONS <<<"$REASONS_RAW"
        for reason in "${REASONS[@]}"; do
            reason="${reason// /}"
            [[ -z "$reason" || "$reason" == "none" || "$reason" == *-report ]] && continue

            case "$reason" in
                toner-empty*|marker-supply-empty*|developer-empty*|marker-waste-full*|opc-life-over*|media-jam*|fuser-over-temp*|fuser-under-temp*)
                    ACTIVE_REASONS["$reason"]=1
                    record_and_notify "CRITICAL" "$PRINTER" "reason_${reason}" "Printer reported condition: ${reason}."
                    ;;
                toner-low*|marker-supply-low*|developer-low*|marker-waste-almost-full*|opc-near-eol*|door-open*|cover-open*|interlock-open*)
                    ACTIVE_REASONS["$reason"]=1
                    record_and_notify "WARNING" "$PRINTER" "reason_${reason}" "Printer reported condition: ${reason}."
                    ;;
            esac
        done
    fi

    # Clear previously recorded reason alerts that are no longer reported
    if [[ -d "$STATE_DIR" ]]; then
        shopt -s nullglob
        for state_file in "${STATE_DIR}/$(sanitize_key "${PRINTER}__reason_")"* ; do
            base="$(basename "$state_file")"
            reason_part="${base#"$(sanitize_key "${PRINTER}__reason_")"}"
            reason_part="${reason_part%__CRITICAL}"
            reason_part="${reason_part%__WARNING}"
            if [[ -z "${ACTIVE_REASONS[$reason_part]:-}" ]]; then
                rm -f "$state_file"
            fi
        done
        shopt -u nullglob
    fi
    unset ACTIVE_REASONS
done < <(lpstat -v 2>/dev/null || true)
