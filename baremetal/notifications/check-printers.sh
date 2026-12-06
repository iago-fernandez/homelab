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
STATUS_FILE="${PRINTER_STATUS_FILE:-/var/lib/homelab/homepage/printers.json}"
REPEAT_SECONDS="$(( REPEAT_DAYS * 86400 ))"
NOW_TS="$(date +%s)"

sanitize_key() {
    printf '%s' "$1" | tr -c 'A-Za-z0-9._-' '_'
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

query_snmp_attrs() {
    local host="$1"
    command -v python3 >/dev/null 2>&1 || return 1

    python3 - "$host" <<'PY'
import socket
import sys

host = sys.argv[1]


def encode_oid(oid_str):
    parts = [int(x) for x in oid_str.strip(".").split(".")]
    out = bytes([40 * parts[0] + parts[1]])
    for p in parts[2:]:
        if p < 128:
            out += bytes([p])
        else:
            b = []
            while p:
                b.append(p & 0x7F)
                p >>= 7
            b.reverse()
            for i in range(len(b) - 1):
                out += bytes([b[i] | 0x80])
            out += bytes([b[-1]])
    return bytes([0x06, len(out)]) + out


def tlv(tag, val):
    length = len(val)
    if length < 128:
        lb = bytes([length])
    else:
        b = length.to_bytes((length.bit_length() + 7) // 8, "big")
        lb = bytes([0x80 | len(b)]) + b
    return bytes([tag]) + lb + val


def parse_tlv(buf, pos):
    tag = buf[pos]
    pos += 1
    length = buf[pos]
    pos += 1
    if length & 0x80:
        n = length & 0x7F
        length = int.from_bytes(buf[pos : pos + n], "big")
        pos += n
    val = buf[pos : pos + length]
    return tag, val, pos + length


def snmp_get(sock, oid_str):
    oid = encode_oid(oid_str)
    vb = tlv(0x30, oid + b"\x05\x00")
    vbl = tlv(0x30, vb)
    pdu = tlv(0xA0, tlv(0x02, b"\x01") + tlv(0x02, b"\x00") + tlv(0x02, b"\x00") + vbl)
    pkt = tlv(0x30, tlv(0x02, b"\x00") + tlv(0x04, b"public") + pdu)
    sock.sendto(pkt, (host, 161))
    data, _ = sock.recvfrom(4096)
    _, seq, _ = parse_tlv(data, 0)
    _, _, p = parse_tlv(seq, 0)  # version
    _, _, p = parse_tlv(seq, p)  # community
    _, pdu_val, _ = parse_tlv(seq, p)
    _, _, p = parse_tlv(pdu_val, 0)  # req-id
    _, err_status, p = parse_tlv(pdu_val, p)
    if int.from_bytes(err_status, "big", signed=True) != 0:
        return None
    _, _, p = parse_tlv(pdu_val, p)  # err-index
    _, vbl_val, _ = parse_tlv(pdu_val, p)
    _, vb_val, _ = parse_tlv(vbl_val, 0)
    _, _, p = parse_tlv(vb_val, 0)  # oid
    vtag, vval, _ = parse_tlv(vb_val, p)
    if vtag == 0x02:
        return int.from_bytes(vval, "big", signed=True)
    if vtag == 0x04:
        return vval
    return None


sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
sock.settimeout(2.0)

try:
    err_bytes = snmp_get(sock, "1.3.6.1.2.1.25.3.5.1.2.1")
except OSError:
    sys.exit(1)

if not isinstance(err_bytes, bytes):
    sys.exit(1)

err_byte0 = err_bytes[0] if len(err_bytes) > 0 else 0
reasons = []
if err_byte0 & 0x10:
    reasons.append("toner-empty-error")
elif err_byte0 & 0x20:
    reasons.append("toner-low-warning")
if err_byte0 & 0x04:
    reasons.append("media-jam-error")
if err_byte0 & 0x08:
    reasons.append("door-open-warning")
if err_byte0 & 0x01:
    reasons.append("service-requested-warning")

names = []
levels = []
for idx in range(1, 9):
    try:
        desc = snmp_get(sock, f"1.3.6.1.2.1.43.11.1.1.6.1.{idx}")
        max_cap = snmp_get(sock, f"1.3.6.1.2.1.43.11.1.1.8.1.{idx}")
        cur_lvl = snmp_get(sock, f"1.3.6.1.2.1.43.11.1.1.9.1.{idx}")
    except OSError:
        break
    if desc is None or cur_lvl is None:
        break
    name = desc.decode("latin-1", errors="ignore").strip("\x00 ").replace(",", " ")
    if not name:
        name = f"Supply {idx}"
    names.append(name)

    if isinstance(max_cap, int) and max_cap > 0 and isinstance(cur_lvl, int) and cur_lvl >= 0:
        pct = max(0, min(100, int((cur_lvl * 100) / max_cap)))
        levels.append(str(pct))
    else:
        if isinstance(cur_lvl, int) and cur_lvl == 0 and "toner" in name.lower():
            if "toner-empty-error" not in reasons:
                reasons.append("toner-empty-error")
        levels.append("-1")

if not names and not reasons:
    sys.exit(1)

if names:
    print(f"        marker-names (1setOf nameWithoutLanguage) = {','.join(names)}")
    print(f"        marker-levels (1setOf integer) = {','.join(levels)}")
print(f"        printer-state-reasons (1setOf keyword) = {','.join(reasons) if reasons else 'none'}")
PY
}

query_printer_attrs() {
    local printer="$1"
    local uri="$2"
    local output=""

    # Query IPP-capable network printers directly when online so USB/direct-WiFi jobs stay fresh
    if [[ "$uri" == ipp://* || "$uri" == ipps://* ]]; then
        output="$(ipptool -T 3 -tv "$uri" get-printer-attributes.test 2>/dev/null || true)"
        if grep -qE '^[[:space:]]+(marker-levels|printer-state-reasons)[[:space:]]' <<<"$output"; then
            printf 'SOURCE=live\n%s\n' "$output"
            return 0
        fi
    fi

    # Query AppSocket/LPD network printers via standard SNMP Printer-MIB (RFC 2790/3805) when online
    if [[ "$uri" =~ ^(socket|lpd)://([^:/]+) ]]; then
        output="$(query_snmp_attrs "${BASH_REMATCH[2]}" 2>/dev/null || true)"
        if grep -qE '^[[:space:]]+(marker-levels|printer-state-reasons)[[:space:]]' <<<"$output"; then
            printf 'SOURCE=live\n%s\n' "$output"
            return 0
        fi
    fi

    # Fall back to CUPS cached attributes when the printer is powered off or uses local USB
    output="$(ipptool -T 3 -tv "ipp://localhost:631/printers/${printer}" get-printer-attributes.test 2>/dev/null || true)"
    if [[ -n "$output" ]]; then
        printf 'SOURCE=cache\n%s\n' "$output"
    fi
}

update_status_json() {
    local names_raw="$1"
    local levels_raw="$2"
    local reasons_raw="$3"
    local source_mode="${4:-live}"

    [[ -n "$STATUS_FILE" ]] || return 0
    command -v python3 >/dev/null 2>&1 || return 0

    local status_dir
    status_dir="$(dirname "$STATUS_FILE")"
    mkdir -p "$status_dir"
    chmod 755 "$status_dir"

    python3 - "$STATUS_FILE" "$names_raw" "$levels_raw" "$reasons_raw" "$source_mode" <<'PY'
import json
import os
import sys

path, names_raw, levels_raw, reasons_raw, source_mode = sys.argv[1:6]
names = [n.strip() for n in names_raw.split(",") if n.strip()]
levels = [l.strip() for l in levels_raw.split(",") if l.strip()]
reasons = [r.strip().lower() for r in reasons_raw.split(",") if r.strip()]

if not names or not levels:
    sys.exit(0)

data = {}
if os.path.exists(path):
    try:
        with open(path, "r", encoding="utf-8") as fh:
            loaded = json.load(fh)
            if isinstance(loaded, dict):
                data = loaded
    except (OSError, ValueError):
        data = {}

pairs = []
for idx, raw_lvl in enumerate(levels):
    name = names[idx] if idx < len(names) else f"Supply {idx + 1}"
    try:
        lvl = int(raw_lvl)
    except ValueError:
        lvl = -1
    pairs.append((name.lower(), lvl))

is_color = any(k in name for name, _ in pairs for k in ("cyan", "magenta", "yellow"))
section = "color" if is_color else "mono"

# Never overwrite last-known live status with stale CUPS cache when a network printer is powered off
if source_mode == "cache" and section in data:
    sys.exit(0)

if is_color:
    color = dict(data.get("color", {}))
    for name, lvl in pairs:
        if not (0 <= lvl <= 100):
            continue
        if "black" in name:
            color["black"] = lvl
        elif "cyan" in name:
            color["cyan"] = lvl
        elif "magenta" in name:
            color["magenta"] = lvl
        elif "yellow" in name:
            color["yellow"] = lvl
    if color:
        data["color"] = color
else:
    mono = dict(data.get("mono", {}))
    for name, lvl in pairs:
        if "drum" in name or "opc" in name:
            if 0 <= lvl <= 100:
                mono["drum"] = lvl
            elif any(r.startswith("opc-life-over") for r in reasons):
                mono["drum"] = "Empty"
            elif any(r.startswith("opc-near-eol") for r in reasons):
                mono["drum"] = "Low"
        elif "toner" in name or "black" in name:
            if 0 <= lvl <= 100:
                mono["toner"] = f"{lvl}%"
            elif any(r.startswith(("toner-empty", "marker-supply-empty")) for r in reasons):
                mono["toner"] = "Empty"
            elif any(r.startswith(("toner-low", "marker-supply-low")) for r in reasons):
                mono["toner"] = "Low"
            else:
                mono["toner"] = "OK"
    if mono:
        data["mono"] = mono

tmp_path = f"{path}.tmp"
with open(tmp_path, "w", encoding="utf-8") as fh:
    json.dump(data, fh, indent=2, sort_keys=True)
    fh.write("\n")
os.chmod(tmp_path, 0o644)
os.replace(tmp_path, path)
PY
}

while IFS= read -r line; do
    [[ "$line" =~ ^device\ for\ ([^:]+):\ (.+)$ ]] || continue
    PRINTER="${BASH_REMATCH[1]}"
    URI="${BASH_REMATCH[2]}"

    ATTRS="$(query_printer_attrs "$PRINTER" "$URI")"
    [[ -n "$ATTRS" ]] || continue

    SOURCE_MODE="cache"
    if [[ "$ATTRS" == SOURCE=live$'\n'* ]]; then
        SOURCE_MODE="live"
    fi

    NAMES_RAW="$(extract_attr "$ATTRS" "marker-names")"
    LEVELS_RAW="$(extract_attr "$ATTRS" "marker-levels")"
    REASONS_RAW="$(extract_attr "$ATTRS" "printer-state-reasons")"

    if [[ -n "$NAMES_RAW" && -n "$LEVELS_RAW" ]]; then
        update_status_json "$NAMES_RAW" "$LEVELS_RAW" "$REASONS_RAW" "$SOURCE_MODE"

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
                toner-low*|marker-supply-low*|developer-low*|marker-waste-almost-full*|opc-near-eol*|door-open*|cover-open*|interlock-open*|service-requested*)
                    ACTIVE_REASONS["$reason"]=1
                    record_and_notify "WARNING" "$PRINTER" "reason_${reason}" "Printer reported condition: ${reason}."
                    ;;
            esac
        done
    fi

    # Clear previously recorded reason alerts only when confirmed by a live query
    if [[ "$SOURCE_MODE" == "live" && -d "$STATE_DIR" ]]; then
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
