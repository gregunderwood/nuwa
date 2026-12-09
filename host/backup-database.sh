#!/usr/bin/env bash
# Usage: backup-database.sh [label]: nightly from <app>-backup.timer, or labelled before a release.
set -euo pipefail
host_directory=$(dirname "$(readlink -f "$0")")
# shellcheck source=host/nuwa-config.sh
. "$host_directory/nuwa-config.sh"
load_nuwa_config
: "${BACKUP_BUCKET:?}" "${AWS_REGION:?}"

# The timestamp leads, so "latest" in restore-database.sh still sorts by time.
backup_key="postgres/$(date -u +%Y-%m-%dT%H%M%SZ)${1:+-$1}.dump"
staging_file=$DATA_DIRECTORY/backup-in-progress.dump

# Backups take turns, so one fixed staging file serves them all and an interrupted one cannot pile up.
exec {backup_lock}>"$DATA_DIRECTORY/backup.lock"
flock "$backup_lock"

cd "$APP_DIRECTORY"
trap 'rm -f "$staging_file"' EXIT

docker compose exec -T "$DATABASE_SERVICE" \
  pg_dump --username "$DATABASE_USER" --format custom "$DATABASE_NAME" >"$staging_file"
# Uploads only a dump that pg_restore can read, so the newest backup is never a truncated one.
docker compose exec -T "$DATABASE_SERVICE" pg_restore --list <"$staging_file" >/dev/null
aws s3 cp "$staging_file" "s3://$BACKUP_BUCKET/$backup_key" \
  --region "$AWS_REGION" --sse AES256 --only-show-errors

echo "Backed up to s3://$BACKUP_BUCKET/$backup_key ($(stat -c %s "$staging_file") bytes)"
