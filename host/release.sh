#!/usr/bin/env bash
# Usage: release.sh <backup label> [<previous image>...], from the compose directory, with each
# <SERVICE>_IMAGE naming the new release. Previous images follow the order of IMAGES in nuwa.env.
set -euo pipefail
host_directory=$(dirname "$(readlink -f "$0")")
# shellcheck source=host/nuwa-config.sh
. "$host_directory/nuwa-config.sh"
load_nuwa_config

backup_label=${1:?backup label}
shift
previous_images=("$@")
mapfile -t services < <(image_services)

main() {
  assert_one_previous_image_per_service
  if has_database; then
    docker compose up -d --no-recreate --wait --wait-timeout "$HEALTHY_TIMEOUT_SECONDS" "$DATABASE_SERVICE"
    "$host_directory/backup-database.sh" "$backup_label"
  fi

  local migrations_before=0
  if has_migrations; then
    migrations_before=$(count_applied_migrations)
    # Each migration commits on its own, so a failure can leave earlier ones from this run applied.
    if ! run_in_new_release "$MIGRATE_COMMAND"; then
      echo "A migration failed; the current release keeps serving."
      revert_migrations_since "$migrations_before"
      exit 1
    fi
  fi

  if ! docker compose up -d --wait --wait-timeout "$HEALTHY_TIMEOUT_SECONDS" --remove-orphans; then
    docker compose logs --tail 50 || true
    echo "The new release never became healthy."
    # The previous images run on the new schema; the new release would not run on the old one.
    restore_previous_images
    if has_migrations; then
      revert_migrations_since "$migrations_before"
    fi
    exit 1
  fi
}

assert_one_previous_image_per_service() {
  local previous_image_count=${#previous_images[@]}
  if [ "$previous_image_count" -ne 0 ] && [ "$previous_image_count" -ne "${#services[@]}" ]; then
    echo "Got $previous_image_count previous images for ${#services[@]} services (${services[*]})." >&2
    exit 2
  fi
}

# Only the new image knows the `down` of the migrations it brought, so it reverts them.
revert_migrations_since() {
  local applied_migrations migrations_to_revert reverted_migrations reverted_count=0
  if ! applied_migrations=$(count_applied_migrations); then
    echo "ROLLBACK INCOMPLETE: could not read which migrations are applied." \
      "The restore point is the backup labelled $backup_label."
    return
  fi
  migrations_to_revert=$((applied_migrations - $1))
  [ "$migrations_to_revert" -gt 0 ] || return 0
  reverted_migrations=$(newest_migrations "$migrations_to_revert") || reverted_migrations='names unavailable'
  for revert_number in $(seq 1 "$migrations_to_revert"); do
    echo "Reverting migration $revert_number of $migrations_to_revert"
    if ! run_in_new_release "$REVERT_MIGRATION_COMMAND"; then
      echo "ROLLBACK INCOMPLETE: a revert failed with $((migrations_to_revert - reverted_count)) of" \
        "[${reverted_migrations//$'\n'/, }] still applied. The restore point is the backup labelled $backup_label."
      return
    fi
    reverted_count=$((reverted_count + 1))
  done
  echo "Rolled back: reverted migrations [${reverted_migrations//$'\n'/, }]"
}

restore_previous_images() {
  [ "${#previous_images[@]}" -gt 0 ] || return 0
  local restored_images previous_image_variables=() index
  restored_images=$(join_with_and "${previous_images[@]}")
  for index in "${!previous_images[@]}"; do
    previous_image_variables+=("$(image_variable_name "${services[$index]}")=${previous_images[$index]}")
  done
  if env "${previous_image_variables[@]}" \
    docker compose up -d --wait --wait-timeout "$HEALTHY_TIMEOUT_SECONDS" --remove-orphans; then
    echo "Rolled back: restored $restored_images"
  else
    echo "ROLLBACK INCOMPLETE: the previous images $restored_images never became healthy."
  fi
}

join_with_and() {
  local joined=$1
  shift
  while [ $# -gt 1 ]; do
    joined+=", $1"
    shift
  done
  [ $# -eq 0 ] || joined+=" and $1"
  echo "$joined"
}

run_in_new_release() {
  local command_words
  read -r -a command_words <<<"$1"
  docker compose run --rm --no-deps -T "$MIGRATION_SERVICE" "${command_words[@]}"
}

count_applied_migrations() {
  local migrations_table
  migrations_table=$(query_database "SELECT to_regclass('public.$MIGRATIONS_TABLE')") || return 1
  if [ -z "$migrations_table" ]; then
    echo 0
  else
    query_database "SELECT count(*) FROM $MIGRATIONS_TABLE"
  fi
}

newest_migrations() {
  query_database "SELECT $MIGRATION_NAME_COLUMN FROM $MIGRATIONS_TABLE ORDER BY $MIGRATION_ORDER_COLUMN DESC LIMIT $1"
}

query_database() {
  docker compose exec -T "$DATABASE_SERVICE" psql --username "$DATABASE_USER" --dbname "$DATABASE_NAME" \
    --tuples-only --no-align --command "$1"
}

main
