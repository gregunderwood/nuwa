#!/usr/bin/env bash
# Usage: restore-database.sh <backup key | latest> <target database>
# Restoring over the live database means stopping the services that use it first.
set -euo pipefail
host_directory=$(dirname "$(readlink -f "$0")")
# shellcheck source=host/nuwa-config.sh
. "$host_directory/nuwa-config.sh"
load_nuwa_config
: "${BACKUP_BUCKET:?}" "${AWS_REGION:?}"
requested_backup=${1:?backup key or "latest"}
target_database=${2:?target database}

download_file=$(mktemp "$DATA_DIRECTORY/restore-XXXXXX.dump")
trap 'rm -f "$download_file"' EXIT

main() {
  local backup_key
  backup_key=$(resolve_backup_key)
  echo "Restoring s3://$BACKUP_BUCKET/$backup_key into $target_database"
  aws s3 cp "s3://$BACKUP_BUCKET/$backup_key" "$download_file" \
    --region "$AWS_REGION" --only-show-errors
  cd "$APP_DIRECTORY"
  create_target_database_if_missing
  docker compose exec -T "$DATABASE_SERVICE" pg_restore --username "$DATABASE_USER" \
    --dbname "$target_database" --clean --if-exists --no-owner <"$download_file"
  echo "Restored $backup_key into $target_database"
}

# A pre-deploy backup is restored by its key: after a lost volume, the newest one is of an empty database.
resolve_backup_key() {
  if [ "$requested_backup" != latest ]; then
    echo "$requested_backup"
    return
  fi
  aws s3api list-objects-v2 --region "$AWS_REGION" \
    --bucket "$BACKUP_BUCKET" --prefix postgres/ \
    --query "sort_by(Contents[?!contains(Key, '-pre-deploy-')], &Key)[-1].Key" --output text
}

create_target_database_if_missing() {
  local database_exists
  database_exists=$(docker compose exec -T "$DATABASE_SERVICE" psql --username "$DATABASE_USER" \
    --dbname postgres --tuples-only --no-align \
    --command "SELECT 1 FROM pg_database WHERE datname = '$target_database'")
  if [ "$database_exists" != 1 ]; then
    docker compose exec -T "$DATABASE_SERVICE" createdb --username "$DATABASE_USER" "$target_database"
  fi
}

main
