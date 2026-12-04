#!/usr/bin/env bash
# Nightly MySQL dump for the self-hosted deployment. See docs/self-hosting.md.
# Usage: scripts/backup-db.sh [backup_dir]   (default: ./backups, keeps 14 days)
set -euo pipefail

cd "$(dirname "$0")/.."
BACKUP_DIR="${1:-./backups}"
KEEP_DAYS="${KEEP_DAYS:-14}"
mkdir -p "$BACKUP_DIR"

OUT="$BACKUP_DIR/tracker-$(date +%Y-%m-%d_%H%M).sql.gz"

docker compose exec -T mysql sh -c \
  'exec mysqldump -uroot -p"$MYSQL_ROOT_PASSWORD" --single-transaction --routines --triggers tracker' \
  | gzip > "$OUT"

# Fail loudly if the dump came out empty
if [ "$(gzip -dc "$OUT" | head -c 100 | wc -c)" -lt 100 ]; then
  echo "Backup looks empty: $OUT" >&2
  exit 1
fi

find "$BACKUP_DIR" -name 'tracker-*.sql.gz' -mtime +"$KEEP_DAYS" -delete
echo "Wrote $OUT"
