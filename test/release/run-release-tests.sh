#!/usr/bin/env bash
# Runs host/release.sh against a toy app on the local Docker, through a first release, both rollback paths and a restore.
set -euo pipefail
test_dir=$(dirname "$(readlink -f "$0")")
nuwa_root=$(dirname "$(dirname "$test_dir")")
release_script=$nuwa_root/host/release.sh
image_name=nuwa-release-test

scratch_dir=$(mktemp -d)
export NUWA_CONFIG=$test_dir/nuwa.env
export APP_DIRECTORY=$test_dir
export DATA_DIRECTORY=$scratch_dir
export FAKE_S3=$scratch_dir/s3
export PATH=$test_dir/fake-aws:$PATH
export COMPOSE_PROJECT_NAME=nuwa-release-test
release_log=$scratch_dir/release.log

main() {
  cd "$test_dir"
  trap clean_up EXIT
  build_image v1 '001_create_notes'
  build_image v2 '001_create_notes 002_add_note_body'
  build_image broken-migration '001_create_notes 002_add_note_body 003_fail'
  build_image unhealthy '001_create_notes 002_add_note_body 003_create_tags' false

  it_releases_onto_an_empty_database_after_a_backup
  it_keeps_serving_when_a_migration_fails
  it_restores_images_and_reverts_migrations_when_the_release_is_unhealthy
  it_restores_a_backup_into_a_scratch_database
  it_releases_the_next_version
  echo "All release tests passed."
}

it_releases_onto_an_empty_database_after_a_backup() {
  APP_IMAGE=$image_name:v1 "$release_script" first
  ls "$FAKE_S3"/test-backups/postgres/*-first.dump >/dev/null || fail 'no backup before migrating'
  expect_applied_migrations '001_create_notes'
}

it_keeps_serving_when_a_migration_fails() {
  local app_container
  app_container=$(docker compose ps -q app)
  expect_release_to_fail broken-migration failed-migration "$image_name:v1"
  [ "$(docker compose ps -q app)" = "$app_container" ] || fail 'the app container was replaced'
  expect_in_log 'Rolled back: reverted migrations \[002_add_note_body\]'
  expect_applied_migrations '001_create_notes'
}

it_restores_images_and_reverts_migrations_when_the_release_is_unhealthy() {
  expect_release_to_fail unhealthy unhealthy "$image_name:v1"
  expect_in_log "Rolled back: restored $image_name:v1"
  expect_in_log 'Rolled back: reverted migrations \[003_create_tags, 002_add_note_body\]'
  expect_applied_migrations '001_create_notes'
  [ "$(docker inspect --format '{{.Config.Image}}' "$(docker compose ps -q app)")" = "$image_name:v1" ] ||
    fail 'the previous image was not restored'
}

it_restores_a_backup_into_a_scratch_database() {
  local backup_with_notes
  backup_with_notes=$(cd "$FAKE_S3/test-backups" && ls postgres/*-failed-migration.dump)
  APP_IMAGE=unused "$nuwa_root/host/restore-database.sh" "$backup_with_notes" restore_drill
  [ "$(query_database restore_drill "SELECT to_regclass('notes')")" = notes ] || fail 'the restore lacks the notes table'
}

it_releases_the_next_version() {
  APP_IMAGE=$image_name:v2 "$release_script" next "$image_name:v1"
  expect_applied_migrations '001_create_notes 002_add_note_body'
}

build_image() {
  local tag=$1 migrations=$2 is_healthy=${3:-true}
  docker build --quiet --tag "$image_name:$tag" \
    --build-arg MIGRATIONS="$migrations" --build-arg IS_HEALTHY="$is_healthy" . >/dev/null
}

expect_release_to_fail() {
  local tag=$1 label=$2 previous_image=$3
  if APP_IMAGE=$image_name:$tag "$release_script" "$label" "$previous_image" >"$release_log" 2>&1; then
    cat "$release_log"
    fail "the $tag release went ahead"
  fi
  cat "$release_log"
}

expect_in_log() {
  grep -q "$1" "$release_log" || fail "the release log lacks: $1"
}

expect_applied_migrations() {
  local applied
  applied=$(query_database release 'SELECT name FROM migrations ORDER BY id' | paste -sd ' ')
  [ "$applied" = "$1" ] || fail "applied migrations are [$applied], expected [$1]"
}

query_database() {
  APP_IMAGE=unused docker compose exec -T postgres psql -U release -d "$1" -tAc "$2"
}

fail() {
  echo "FAILED: $1" >&2
  exit 1
}

clean_up() {
  APP_IMAGE=unused docker compose down --volumes --remove-orphans >/dev/null 2>&1 || true
  rm -rf "$scratch_dir"
}

main
