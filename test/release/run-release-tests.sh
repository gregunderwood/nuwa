#!/usr/bin/env bash
# Runs the host scripts against a toy app on the local Docker: a first release, both rollback paths, a restore,
# and activate-release.sh writing and then restoring the host's .env.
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
export FAKE_SYSTEMCTL_LOG=$scratch_dir/systemctl.log
release_log=$scratch_dir/release.log
activation_dir=$scratch_dir/activation
activation_project=nuwa-activate-test
registry=nuwa.test
REAL_DOCKER=$(command -v docker)
export REAL_DOCKER

main() {
  cd "$test_dir"
  trap clean_up EXIT
  build_image v1 '001_create_notes'
  build_image v2 '001_create_notes 002_add_note_body'
  build_image broken-migration '001_create_notes 002_add_note_body 003_fail'
  build_image unhealthy '001_create_notes 002_add_note_body 003_create_tags' false

  it_releases_onto_an_empty_database_after_a_backup
  it_refuses_migrations_it_could_not_revert
  it_keeps_serving_when_a_migration_fails
  it_restores_images_and_reverts_migrations_when_the_release_is_unhealthy
  it_restores_a_backup_into_a_scratch_database
  it_releases_the_next_version

  prepare_activation
  it_activates_a_first_release_with_its_secrets_and_backup_timer
  it_puts_the_previous_release_back_in_env_when_activation_fails
  echo "All release tests passed."
}

it_releases_onto_an_empty_database_after_a_backup() {
  APP_IMAGE=$image_name:v1 "$release_script" first
  ls "$FAKE_S3"/test-backups/postgres/*-first.dump >/dev/null || fail 'no backup before migrating'
  expect_applied_migrations '001_create_notes'
}

it_refuses_migrations_it_could_not_revert() {
  local backups_before
  backups_before=$(count_backups)
  if REVERT_MIGRATION_COMMAND='' APP_IMAGE=$image_name:v2 "$release_script" no-revert >"$release_log" 2>&1; then
    cat "$release_log"
    fail 'a release ran migrations with no way to revert them'
  fi
  expect_in_log 'missing REVERT_MIGRATION_COMMAND'
  [ "$(count_backups)" = "$backups_before" ] || fail 'it backed up before refusing'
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

prepare_activation() {
  mkdir -p "$activation_dir/app" "$activation_dir/etc" "$activation_dir/systemd"
  cp docker-compose.yml "$activation_dir/app/"
  docker tag "$image_name:v1" "$registry/release/app:v1"
  docker tag "$image_name:v1" "$registry/release/worker:v1"
  docker tag "$image_name:unhealthy" "$registry/release/app:broken"
  docker tag "$image_name:v2" "$registry/release/worker:broken"
}

it_activates_a_first_release_with_its_secrets_and_backup_timer() {
  activate v1 || fail 'the first activation failed'
  local host_env=$activation_dir/app/.env
  expect_line "$host_env" 'COMPOSE_FILE=docker-compose.yml'
  expect_line "$host_env" 'IMAGE_TAG=v1'
  expect_line "$host_env" "APP_IMAGE=$registry/release/app:v1"
  expect_line "$host_env" "WORKER_IMAGE=$registry/release/worker:v1"
  expect_line "$host_env" 'DATABASE_PASSWORD=secret-for-database-password'
  expect_line "$host_env" 'SESSION_SECRET=secret-for-session-secret'
  [ "$(stat -c %a "$host_env")" = 600 ] || fail 'the .env holding secrets is readable by others'
  expect_line "$activation_dir/etc/backup.env" 'BACKUP_BUCKET=test-backups'
  expect_line "$activation_dir/systemd/release-backup.service" "ExecStart=$activation_dir/app/host/backup-database.sh"
  expect_line "$activation_dir/systemd/release-backup.service" "EnvironmentFile=$activation_dir/etc/backup.env"
  expect_line "$activation_dir/systemd/release-backup.timer" 'OnCalendar=*-*-* 10:30:00 UTC'
  expect_line "$FAKE_SYSTEMCTL_LOG" 'enable --now release-backup.timer'
  [ -e "$activation_dir/after-release-ran" ] || fail 'the after-release command did not run'
}

it_puts_the_previous_release_back_in_env_when_activation_fails() {
  rm -f "$activation_dir/after-release-ran"
  if activate broken >"$release_log" 2>&1; then
    cat "$release_log"
    fail 'the broken release went ahead'
  fi
  cat "$release_log"
  local host_env=$activation_dir/app/.env
  expect_line "$host_env" 'IMAGE_TAG=v1'
  expect_line "$host_env" "APP_IMAGE=$registry/release/app:v1"
  expect_line "$host_env" "WORKER_IMAGE=$registry/release/worker:v1"
  expect_line "$host_env" 'DATABASE_PASSWORD=secret-for-database-password'
  expect_running_image app "$registry/release/app:v1"
  expect_running_image worker "$registry/release/worker:v1"
  [ ! -e "$activation_dir/after-release-ran" ] || fail 'the after-release command ran after a failed release'
}

activate() {
  APP_DIRECTORY=$activation_dir/app \
    COMPOSE_PROJECT_NAME=$activation_project \
    IMAGES='app=Dockerfile worker=Dockerfile' \
    COMPOSE_FILES=docker-compose.yml \
    SITE_DOMAIN=release.example \
    SECRETS='DATABASE_PASSWORD=database-password SESSION_SECRET=session-secret' \
    ALERTS_TOPIC_ARN=arn:aws:sns:ca-central-1:111111111111:release-alerts \
    HOST_CONFIG_DIRECTORY=$activation_dir/etc \
    SYSTEMD_DIRECTORY=$activation_dir/systemd \
    AFTER_RELEASE_COMMAND="touch $activation_dir/after-release-ran" \
    FAKE_SYSTEMCTL_LOG=$FAKE_SYSTEMCTL_LOG \
    PATH=$test_dir/fake-host:$PATH \
    "$nuwa_root/host/activate-release.sh" "$1" "$registry"
}

expect_line() {
  grep -qxF "$2" "$1" || fail "$1 lacks the line: $2"
}

expect_running_image() {
  local service=$1 expected_image=$2 container
  container=$(cd "$activation_dir/app" && COMPOSE_PROJECT_NAME=$activation_project docker compose ps -q "$service")
  [ "$(docker inspect --format '{{.Config.Image}}' "$container")" = "$expected_image" ] ||
    fail "$service is not running $expected_image"
}

count_backups() {
  find "$FAKE_S3/test-backups/postgres" -name '*.dump' | wc -l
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
  if [ -f "$activation_dir/app/docker-compose.yml" ]; then
    (cd "$activation_dir/app" && COMPOSE_PROJECT_NAME=$activation_project \
      docker compose down --volumes --remove-orphans >/dev/null 2>&1) || true
  fi
  docker image rm "$registry/release/app:v1" "$registry/release/worker:v1" \
    "$registry/release/app:broken" "$registry/release/worker:broken" >/dev/null 2>&1 || true
  rm -rf "$scratch_dir"
}

main
