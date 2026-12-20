#!/usr/bin/env bash
set -euo pipefail
umask 077

ENV_FILE="${1:-/etc/homelab-backup.env}"
if [[ ! -f "$ENV_FILE" ]]; then
    echo "Backup environment file not found: $ENV_FILE" >&2
    exit 1
fi

set -a
# shellcheck source=/dev/null
source "$ENV_FILE"
set +a

export RESTIC_REPOSITORY
export RESTIC_PASSWORD

STAGE_DIR="/tmp/homelab-backup-stage"
rm -rf "$STAGE_DIR"
mkdir -p -m 700 "$STAGE_DIR"
START_TS="$(date +%s)"
NOTIFY_BIN="/usr/local/sbin/notify-telegram.sh"

notify() {
    if [[ -x "$NOTIFY_BIN" ]]; then
        "$NOTIFY_BIN" "$1" "$2" "$3" || true
    fi
}

cleanup() {
    rm -rf "$STAGE_DIR"
}

on_error() {
    local exit_code="$?"
    local line_no="$1"
    notify "WARNING" "Nightly Backup Failed" "Restic backup failed at line ${line_no} with exit code ${exit_code}. Check journalctl -u homelab-backup.service."
}

trap cleanup EXIT
trap 'on_error $LINENO' ERR

# Dump PostgreSQL and MariaDB cleanly without stopping containers
docker exec "$POSTGRES_CONTAINER" \
    pg_dump -U "$POSTGRES_USER" "$POSTGRES_DB" \
    > "$STAGE_DIR/postgres_${POSTGRES_DB}.sql"

docker exec "$MARIADB_CONTAINER" \
    mariadb-dump -u root -p"$MARIADB_ROOT_PASSWORD" \
    --all-databases --single-transaction --quick \
    > "$STAGE_DIR/mariadb_seafile_all.sql"

if ! restic snapshots >/dev/null 2>&1; then
    mkdir -p "$RESTIC_REPOSITORY"
    restic init
fi

BACKUP_PATHS=(
    "$STAGE_DIR"
    "$HOMELAB_DIR/docker/home-library-api/uploads"
    "$HOMELAB_DIR/docker/nginx_data"
    "$HOMELAB_DIR/docker/beszel_data"
    "$HOMELAB_DIR/docker/vaultwarden_data"
    "$HOMELAB_DIR/docker/.env"
    "$HOMELAB_DIR/docker/home-library-api/.env"
    "/etc/wireguard"
    "/etc/nut"
    "/etc/cups"
    "/etc/ufw"
    "/etc/ssh/sshd_config"
    "/etc/ssh/sshd_config.d"
    "/etc/homelab-backup.env"
    "/etc/homelab-notify.env"
)

EXISTING_PATHS=()
for path in "${BACKUP_PATHS[@]}"; do
    if [[ -e "$path" ]]; then
        EXISTING_PATHS+=("$path")
    fi
done

restic backup \
    --compression auto \
    --tag homelab-nightly \
    "${EXISTING_PATHS[@]}"

restic forget \
    --group-by host,tags \
    --keep-daily "${KEEP_DAILY:-7}" \
    --keep-weekly "${KEEP_WEEKLY:-4}" \
    --keep-monthly "${KEEP_MONTHLY:-6}" \
    --prune

restic check --read-data-subset=5%

ELAPSED="$(( $(date +%s) - START_TS ))"
REPO_SIZE="$(du -sh "$RESTIC_REPOSITORY" | awk '{print $1}')"
notify "INFO" "Nightly Backup Completed" "Restic snapshot and integrity check passed in ${ELAPSED}s. Repository size: ${REPO_SIZE}."
