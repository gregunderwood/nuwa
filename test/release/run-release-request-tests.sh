#!/usr/bin/env bash
# Usage: run-release-request-tests.sh [<case>...]: every case with no names. Stages versions of a toy app the way
# deploy-to-host.sh does, asks for them from inside a container, and runs the request handler the way systemd would.
set -euo pipefail
test_dir=$(dirname "$(readlink -f "$0")")
nuwa_root=$(dirname "$(dirname "$test_dir")")
# shellcheck source=test/release/test-helpers.sh
. "$test_dir/test-helpers.sh"

scratch_dir=$(mktemp -d)
registry=nuwa.test
first_version=v1.0.0
next_version=v1.1.0
unhealthy_version=v1.2.0
version_missing_from_ecr=v1.3.0
version_never_staged=v2.0.0
version_with_new_service=v1.4.0
unhealthy_version_with_new_service=v1.5.0
release_images='app=Dockerfile worker=Dockerfile'
images_with_search="$release_images search=Dockerfile"
container_request_dir=/run/nuwa/release-request
container_status_dir=/run/nuwa/release-status

export APP_DIRECTORY=$scratch_dir/app
export DATA_DIRECTORY=$scratch_dir/data
export HOST_CONFIG_DIRECTORY=$scratch_dir/etc
export SYSTEMD_DIRECTORY=$scratch_dir/systemd
export RELEASE_ON=request
export RELEASE_REQUESTER_UID
RELEASE_REQUESTER_UID=$(id -u)
export COMPOSE_PROJECT_NAME=nuwa-release-request-test
export SITE_DOMAIN=release.example
export ALERTS_TOPIC_ARN=arn:aws:sns:ca-central-1:111111111111:release-alerts
export AFTER_RELEASE_COMMAND=true
export FAKE_S3=$scratch_dir/s3
export FAKE_ECR_IMAGES=$scratch_dir/ecr-images
export FAKE_SYSTEMCTL_LOG=$scratch_dir/systemctl.log
REAL_DOCKER=$(command -v docker)
export REAL_DOCKER
export PATH=$test_dir/fake-host:$test_dir/fake-aws:$PATH
request_dir=$DATA_DIRECTORY/release-request
status_file=$DATA_DIRECTORY/release-status/status.json
status_history=$DATA_DIRECTORY/release-status/history.jsonl
handler_log=$scratch_dir/handler.log
all_cases=(
  releases-a-requested-version refuses-bad-requests rolls-back-an-unhealthy-release reports-a-failed-release
  rolls-back-a-release-that-adds-a-service rolls-back-to-a-release-with-more-services
)

main() {
  trap clean_up EXIT
  local cases=("$@")
  [ ${#cases[@]} -gt 0 ] || cases=("${all_cases[@]}")
  build_the_versions
  local test_case
  for test_case in "${cases[@]}"; do
    echo "== $test_case"
    start_a_fresh_host
    "it_${test_case//-/_}"
  done
  echo "All release request tests passed."
}

it_releases_a_requested_version() {
  echo "The newest staged version, $version_with_new_service, adds a search service; $next_version has none"
  expect_line "$APP_DIRECTORY/host/nuwa.env" "IMAGES=$images_with_search"
  ask_from_the_app_container "$next_version"
  release_in_the_background
  wait_for_state releasing
  echo "Asking for $next_version again while it releases"
  ask_from_the_app_container "$next_version"
  wait_for_the_handler
  show_the_status_history
  expect_status_entry released "$next_version" "$first_version"
  expect_status refused "$next_version" "$next_version" "$next_version is already released."
  expect_running_image app "$registry/release/app:$next_version"
  expect_compose_file_of "$next_version"
  expect_applied_migrations '001_create_notes 002_add_note_body'
}

it_refuses_bad_requests() {
  local app_container
  app_container=$(compose ps -q app)

  ask_from_the_app_container "$version_missing_from_ecr"
  handle_requests
  expect_status refused "$version_missing_from_ecr" "$first_version" "ECR has no app worker image for $version_missing_from_ecr."

  ask_from_the_app_container "$version_never_staged"
  handle_requests
  expect_status refused "$version_never_staged" "$first_version" \
    "$version_never_staged was never staged on this host; build its tag first."

  local bad_request
  for bad_request in 'v1.1.0; rm -rf /' $'v1.1.0\nv1.2.0' '../../etc' ''; do
    ask_from_the_app_container "$bad_request"
    handle_requests
    expect_status refused '' "$first_version" 'The request must be one line naming a version such as v1.2.3.'
  done

  echo "Pointing the request at a host file from inside the container"
  in_the_app_container "ln -s /etc/shadow $container_request_dir/version"
  handle_requests
  expect_status refused '' "$first_version" 'The request must be one line naming a version such as v1.2.3.'

  echo "Writing the status from inside the container"
  if in_the_app_container "echo forged > $container_status_dir/status.json" 2>/dev/null; then
    fail 'the app container could write the release status'
  fi
  [ "$(compose ps -q app)" = "$app_container" ] || fail 'a refused request replaced the app container'
  expect_running_image app "$registry/release/app:$first_version"
  echo "The app still runs $first_version"
}

it_rolls_back_an_unhealthy_release() {
  ask_from_the_app_container "$unhealthy_version"
  handle_requests
  show_the_status_history
  expect_status_entry releasing "$unhealthy_version" "$first_version"
  expect_status rolled-back "$unhealthy_version" "$first_version" \
    "The release never became healthy. $first_version is serving again."
  expect_running_image app "$registry/release/app:$first_version"
  expect_compose_file_of "$first_version"
  expect_applied_migrations '001_create_notes'
  expect_line "$APP_DIRECTORY/.env" "IMAGE_TAG=$first_version"
}

it_reports_a_failed_release() {
  local app_container
  app_container=$(compose ps -q app)
  echo "ECR is out of reach"
  export FAKE_ECR_UNREACHABLE=1
  ask_from_the_app_container "$next_version"
  handle_requests
  expect_status failed "$next_version" "$first_version" "The images could not be pulled. $first_version keeps serving."
  expect_line "$APP_DIRECTORY/.env" "IMAGE_TAG=$first_version"
  expect_compose_file_of "$first_version"
  [ "$(compose ps -q app)" = "$app_container" ] || fail 'a failed pull replaced the app container'
  unset FAKE_ECR_UNREACHABLE

  echo "Asking for $next_version again once ECR hands it over"
  ask_from_the_app_container "$next_version"
  handle_requests
  expect_status released "$next_version" "$first_version" "$next_version is serving."

  echo "Losing $unhealthy_version's compose file from its staged release"
  rm "$APP_DIRECTORY/releases/$unhealthy_version/docker-compose.yml"
  ask_from_the_app_container "$unhealthy_version"
  if "$APP_DIRECTORY/host/handle-release-request.sh" >"$handler_log" 2>&1; then
    fail 'the handler went ahead without the release files'
  fi
  grep '^Release request:' "$handler_log"
  expect_status failed "$unhealthy_version" "$next_version" \
    'The release stopped unexpectedly. See journalctl -u release-release-request.'
  expect_running_image app "$registry/release/app:$next_version"
}

it_rolls_back_a_release_that_adds_a_service() {
  echo "$unhealthy_version_with_new_service adds a search service and never becomes healthy"
  ask_from_the_app_container "$unhealthy_version_with_new_service"
  handle_requests
  expect_status rolled-back "$unhealthy_version_with_new_service" "$first_version" \
    "The release never became healthy. $first_version is serving again."
  expect_running_image app "$registry/release/app:$first_version"
  expect_compose_file_of "$first_version"
  expect_no_service search
  expect_no_line "$APP_DIRECTORY/.env" SEARCH_IMAGE
  expect_applied_migrations '001_create_notes'
}

it_rolls_back_to_a_release_with_more_services() {
  ask_from_the_app_container "$version_with_new_service"
  handle_requests
  expect_status released "$version_with_new_service" "$first_version" "$version_with_new_service is serving."
  expect_running_image search "$registry/release/search:$version_with_new_service"

  echo "$unhealthy_version has no search service and never becomes healthy"
  ask_from_the_app_container "$unhealthy_version"
  handle_requests
  expect_status rolled-back "$unhealthy_version" "$version_with_new_service" \
    "The release never became healthy. $version_with_new_service is serving again."
  expect_running_image app "$registry/release/app:$version_with_new_service"
  expect_running_image search "$registry/release/search:$version_with_new_service"
  expect_compose_file_of "$version_with_new_service"
  expect_applied_migrations '001_create_notes 002_add_note_body'
}

build_the_versions() {
  build_image v1 '001_create_notes'
  build_image v2 '001_create_notes 002_add_note_body'
  build_image unhealthy '001_create_notes 002_add_note_body 003_create_tags' false
  tag_version "$first_version" v1
  tag_version "$next_version" v2
  tag_version "$unhealthy_version" unhealthy
  tag_version "$version_missing_from_ecr" v2
  tag_version "$version_with_new_service" v2
  tag_version "$unhealthy_version_with_new_service" unhealthy
  for version in "$first_version" "$next_version" "$unhealthy_version"; do
    printf 'release/app:%s\nrelease/worker:%s\n' "$version" "$version" >>"$FAKE_ECR_IMAGES"
  done
  for version in "$version_with_new_service" "$unhealthy_version_with_new_service"; do
    docker tag "$test_image_name:v1" "$registry/release/search:$version"
    printf 'release/app:%s\nrelease/worker:%s\nrelease/search:%s\n' "$version" "$version" "$version" >>"$FAKE_ECR_IMAGES"
  done
}

tag_version() {
  local version=$1 image=$2
  docker tag "$test_image_name:$image" "$registry/release/app:$version"
  docker tag "$test_image_name:v1" "$registry/release/worker:$version"
}

start_a_fresh_host() {
  compose down --volumes --remove-orphans >/dev/null 2>&1 || true
  rm -rf "$APP_DIRECTORY" "$DATA_DIRECTORY" "$HOST_CONFIG_DIRECTORY" "$SYSTEMD_DIRECTORY" "$FAKE_SYSTEMCTL_LOG"
  mkdir -p "$APP_DIRECTORY/releases" "$DATA_DIRECTORY" "$HOST_CONFIG_DIRECTORY" "$SYSTEMD_DIRECTORY"
  local version
  for version in "$first_version" "$next_version" "$unhealthy_version" "$version_missing_from_ecr"; do
    stage "$version" "$release_images" docker-compose.yml
  done
  for version in "$version_with_new_service" "$unhealthy_version_with_new_service"; do
    stage "$version" "$images_with_search" 'docker-compose.yml search.env'
  done
  expect_line "$SYSTEMD_DIRECTORY/release-release-request.path" "PathExists=$request_dir/version"
  expect_line "$SYSTEMD_DIRECTORY/release-release-request.service" \
    "ExecStart=$APP_DIRECTORY/host/handle-release-request.sh"
  expect_line "$FAKE_SYSTEMCTL_LOG" 'enable --now release-release-request.path'
  echo "$first_version > $request_dir/version" >&2
  echo "$first_version" >"$request_dir/version"
  handle_requests
  expect_status released "$first_version" '' "$first_version is serving."
}

# What deploy-to-host.sh sends: the release files, nuwa's host scripts and the version's resolved nuwa.env.
stage() {
  local version=$1 images=$2 release_files=$3 incoming=$APP_DIRECTORY/releases/$1.incoming release_file
  mkdir -p "$incoming"
  for release_file in $release_files; do
    if [ -f "$test_dir/$release_file" ]; then cp "$test_dir/$release_file" "$incoming/"; else touch "$incoming/$release_file"; fi
  done
  mark_the_compose_file "$incoming/docker-compose.yml" "$version"
  [[ " $images " != *' search='* ]] || add_the_search_service "$incoming/docker-compose.yml"
  cp -R "$nuwa_root/host" "$incoming/host"
  resolve_release_config "$images" "$release_files" >"$incoming/host/nuwa.env"
  "$incoming/host/stage-release.sh" "$version" "$registry" >/dev/null
}

# The app container's environment then names the version whose compose file started it.
mark_the_compose_file() {
  sed -i "0,/^    environment:/s//    environment:\n      COMPOSE_FILE_OF: $2/" "$1"
}

add_the_search_service() {
  cat >>"$1" <<'SEARCH'

  search:
    image: ${SEARCH_IMAGE:?set SEARCH_IMAGE}
    init: true
    healthcheck:
      test: ['CMD', 'test', '-f', '/tmp/healthy']
      interval: 2s
      timeout: 2s
      retries: 3
SEARCH
}

resolve_release_config() {
  # shellcheck disable=SC2016 # The script is for the inner shell.
  IMAGES=$1 RELEASE_FILES=$2 COMPOSE_FILES=docker-compose.yml NUWA_CONFIG=$test_dir/nuwa.env \
    bash -c '. "$0/nuwa-config.sh" && load_nuwa_config && print_nuwa_config' "$nuwa_root/host"
}

# Like the compose template: the request folder writable, the status folder read-only, and nothing else of the host.
in_the_app_container() {
  docker run --rm --user "$RELEASE_REQUESTER_UID" --read-only --cap-drop ALL \
    --security-opt no-new-privileges:true --entrypoint sh \
    --volume "$request_dir:$container_request_dir" \
    --volume "$DATA_DIRECTORY/release-status:$container_status_dir:ro" \
    "$test_image_name:v1" -c "$1"
}

ask_from_the_app_container() {
  echo "app container: writes '$1' to $container_request_dir/version"
  in_the_app_container "printf '%s\n' '$1' > $container_request_dir/version.next &&
    mv $container_request_dir/version.next $container_request_dir/version"
}

handle_requests() {
  "$APP_DIRECTORY/host/handle-release-request.sh" >"$handler_log" 2>&1 || {
    cat "$handler_log"
    fail 'the request handler failed'
  }
  grep '^Release request:' "$handler_log"
}

release_in_the_background() {
  "$APP_DIRECTORY/host/handle-release-request.sh" >"$handler_log" 2>&1 &
  handler_pid=$!
}

wait_for_the_handler() {
  wait "$handler_pid" || { cat "$handler_log"; fail 'the request handler failed'; }
}

wait_for_state() {
  local attempt
  for attempt in $(seq 1 100); do
    [ "$(jq -r .state "$status_file" 2>/dev/null)" = "$1" ] && return 0
    sleep 0.1
  done
  fail "the status never became $1 (attempt $attempt)"
}

show_the_status_history() {
  echo "$status_history:"
  sed 's/^/  /' "$status_history"
}

expect_status() {
  local state=$1 requested=$2 previous=$3 reason=$4
  echo "status.json: $(cat "$status_file")"
  jq -e --arg state "$state" --arg requested "$requested" --arg previous "$previous" --arg reason "$reason" \
    '.state == $state and .requested == $requested and .previous == $previous and .reason == $reason' \
    "$status_file" >/dev/null || fail "expected $state of [$requested] after [$previous]: $reason"
}

expect_status_entry() {
  jq -e --arg state "$1" --arg requested "$2" --arg previous "$3" \
    'select(.state == $state and .requested == $requested and .previous == $previous)' \
    "$status_history" >/dev/null || fail "the status history lacks $1 of $2 after $3"
}

expect_running_image() {
  local service=$1 expected_image=$2
  [ "$(docker inspect --format '{{.Config.Image}}' "$(compose ps -q "$service")")" = "$expected_image" ] ||
    fail "$service is not running $expected_image"
}

expect_no_service() {
  [ -z "$(docker ps -q --filter "label=com.docker.compose.project=$COMPOSE_PROJECT_NAME" \
    --filter "label=com.docker.compose.service=$1")" ] || fail "the $1 service is still running"
}

expect_no_line() {
  ! grep -q "^$2=" "$1" || fail "$1 still sets $2"
}

expect_compose_file_of() {
  expect_line "$APP_DIRECTORY/docker-compose.yml" "      COMPOSE_FILE_OF: $1"
  docker inspect --format '{{range .Config.Env}}{{println .}}{{end}}' "$(compose ps -q app)" |
    grep -qxF "COMPOSE_FILE_OF=$1" || fail "the app container was not started by $1's compose file"
}

expect_applied_migrations() {
  local applied
  applied=$(compose exec -T postgres psql -U release -d release -tAc 'SELECT name FROM migrations ORDER BY id' |
    paste -sd ' ')
  [ "$applied" = "$1" ] || fail "applied migrations are [$applied], expected [$1]"
}

# The host's .env names the images once a version is released; before that, only the project name matters.
compose() {
  if [ -f "$APP_DIRECTORY/.env" ]; then
    (cd "$APP_DIRECTORY" && docker compose "$@")
  else
    (cd "$test_dir" && APP_IMAGE=unused docker compose "$@")
  fi
}

clean_up() {
  compose down --volumes --remove-orphans >/dev/null 2>&1 || true
  local version
  for version in "$first_version" "$next_version" "$unhealthy_version" "$version_missing_from_ecr" \
    "$version_with_new_service" "$unhealthy_version_with_new_service"; do
    docker image rm "$registry/release/app:$version" "$registry/release/worker:$version" \
      "$registry/release/search:$version" >/dev/null 2>&1 || true
  done
  rm -rf "$scratch_dir"
}

main "$@"
