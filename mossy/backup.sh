#!/bin/bash

set -euo pipefail

SELFHOST_DIR="$(dirname "$(readlink -f "$0")")"   # the folder this script lives in
BACKUP_ROOT="/root/backups/docker-volumes"
DATE=$(date +%Y-%m-%d)
DEST="$BACKUP_ROOT/$DATE"
RETAIN_DAYS=1   # keeps today's and yesterday's archives; older ones live in B2 (bucket lifecycle rule)

# --- healthchecks.io: report start, then success or failure (with the log tail) on exit ---
# Optional: the backup runs without it; healthchecks.io then alerts on the missing ping.
HC_BACKUP_URL=""
# shellcheck source=/dev/null
[ -f "$SELFHOST_DIR/healthcheck.secret" ] && source "$SELFHOST_DIR/healthcheck.secret"   # HC_BACKUP_URL=https://hc-ping.com/<uuid>
if [ -n "$HC_BACKUP_URL" ]; then
  LOG=$(mktemp)
  exec > >(tee "$LOG") 2>&1
  report() {
    rc=$?
    sleep 1   # let tee flush the last lines
    tail -c 10000 "$LOG" | curl -fsS -m 10 --retry 3 --data-binary @- "$HC_BACKUP_URL/$rc" > /dev/null || true
    rm -f "$LOG"
  }
  trap report EXIT
  curl -fsS -m 10 --retry 3 "$HC_BACKUP_URL/start" > /dev/null || true
fi

# --- B2 upload key (no delete rights): defines the rclone remote "b2:" via environment variables ---
# b2.secret: RCLONE_CONFIG_B2_TYPE=b2, RCLONE_CONFIG_B2_ACCOUNT=<key id>, RCLONE_CONFIG_B2_KEY=<secret>
set -a
# shellcheck source=/dev/null
source "$SELFHOST_DIR/b2.secret"
set +a

mkdir -p $DEST

# --- Pull DB credentials from each project's secret file ---
PAPERLESS_ENV="$SELFHOST_DIR/paperless.secret"
EZBOOK_ENV="$SELFHOST_DIR/ezbookkeeping.secret"

PAPERLESS_DB_USER=$(grep -E '^POSTGRES_USER=' "$PAPERLESS_ENV" | cut -d= -f2-)
PAPERLESS_DB_NAME=$(grep -E '^POSTGRES_DB='   "$PAPERLESS_ENV" | cut -d= -f2-)

EZBOOK_DB_USER=$(grep -E '^POSTGRES_USER=' "$EZBOOK_ENV" | cut -d= -f2-)
EZBOOK_DB_NAME=$(grep -E '^POSTGRES_DB='   "$EZBOOK_ENV" | cut -d= -f2-)

# --- Postgres dumps ---
echo "Dumping paperless-db..."
docker exec paperless-db-1 pg_dump -U "$PAPERLESS_DB_USER" "$PAPERLESS_DB_NAME" | gzip > "$DEST/paperless-db.sql.gz"

echo "Dumping ezbookkeeping-db..."
docker exec ezbookkeeping-db-1 pg_dump -U "$EZBOOK_DB_USER" "$EZBOOK_DB_NAME" | gzip > "$DEST/ezbookkeeping-db.sql.gz"

# --- Volume archives ---
VOLUMES=(
  obsidian_data
  obsidian_etc
  paperless_data
  paperless_media
)

# --- Pre-flight check: fail loudly if an expected volume is missing/renamed ---
for VOL in "${VOLUMES[@]}"; do
  if ! docker volume inspect "$VOL" > /dev/null 2>&1; then
    echo "ERROR: expected volume '$VOL' not found — check for renames before continuing" >&2
    exit 1
  fi
done

for VOL in "${VOLUMES[@]}"; do
  echo "Archiving volume: $VOL"
  docker run --rm \
    -v "${VOL}:/data:ro" \
    -v "${DEST}:/backup" \
    alpine \
    tar czf "/backup/${VOL}.tar.gz" -C /data .
done

# --- Upload today's archives to Backblaze B2 (copy only: B2 expires them, not this script) ---
echo "Uploading to Backblaze B2..."
rclone copy "$DEST" "b2:mossy-volumes/$DATE" \
  --fast-list \
  --transfers 8 \
  --stats 5s \
  --stats-one-line \
  --log-level INFO

# --- Local retention cleanup ---
find "$BACKUP_ROOT" -maxdepth 1 -mindepth 1 -type d -mtime +"$RETAIN_DAYS" -exec rm -rf {} \;

echo "Backup complete: $DEST"
