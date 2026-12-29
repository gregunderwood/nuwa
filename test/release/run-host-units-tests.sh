#!/usr/bin/env bash
# Releases a toy app that ships its own host units, with Docker and systemd faked: what a healthy, a failed and a cut off
# release leave installed, and what a script on the host learns from release.lock.
set -euo pipefail
test_dir=$(dirname "$(readlink -f "$0")")
nuwa_root=$(dirname "$(dirname "$test_dir")")
scratch_dir=$(mktemp -d)
# shellcheck source=test/release/test-helpers.sh
. "$test_dir/test-helpers.sh"
# shellcheck source=test/release/host-units-helpers.sh
. "$test_dir/host-units-helpers.sh"

export SYSTEMD_DIRECTORY=$scratch_dir/systemd
export HOST_CONFIG_DIRECTORY=$scratch_dir/etc
export AFTER_RELEASE_COMMAND=true
export FAKE_DOCKER_LOG=$scratch_dir/docker.log
export FAKE_SYSTEMCTL_LOG=$scratch_dir/systemctl.log
export FAKE_ECR_IMAGES=$scratch_dir/ecr-images
export PATH=$test_dir/fake-docker:$test_dir/fake-host:$test_dir/fake-aws:$PATH
release_lock=$DATA_DIRECTORY/release.lock
request_dir=$DATA_DIRECTORY/release-request
status_file=$DATA_DIRECTORY/release-status/status.json
nuwa_own_unit=$SYSTEMD_DIRECTORY/release-backup.timer
other_app_unit=$SYSTEMD_DIRECTORY/other-greeting.timer
all_cases=(
  installs-units-with-a-healthy-release leaves-units-alone-when-a-release-fails
  puts-the-previous-units-back-when-systemd-refuses-the-new-ones removes-units-a-release-does-not-have
  finishes-a-unit-change-that-was-cut-off refuses-units-it-cannot-install
  tells-when-a-release-is-running follows-the-version-released-on-request
  boots-systemd-nowhere-but-on-github-actions
)

main() {
  trap 'rm -rf "$scratch_dir"' EXIT
  local test_case
  for test_case in "${all_cases[@]}"; do
    echo "== $test_case"
    start_a_fresh_host
    "it_${test_case//-/_}"
  done
  echo "All host unit tests passed."
}

it_installs_units_with_a_healthy_release() {
  release v1 first
  expect_installed first 'Hello from the first release.' '*-*-* 01:00:00'
  expect_line "$SYSTEMD_DIRECTORY/release-greeting.service" \
    'Environment=ALERTS_TOPIC_ARN=arn:aws:sns:ca-central-1:111111111111:release-alerts'
  expect_line "$FAKE_SYSTEMCTL_LOG" 'enable --now release-greeting.timer'

  release v2 second
  expect_installed second 'Hello from the second release.' '*-*-* 05:00:00'
}

it_leaves_units_alone_when_a_release_fails() {
  release v1 first
  local units_before
  units_before=$(describe_installed_units)
  : >"$FAKE_SYSTEMCTL_LOG"

  FAKE_UNREACHABLE_TAG=v2 expect_release_to_fail v2 second
  FAKE_UNHEALTHY_TAG=v2 expect_release_to_fail v2 second
  FAKE_UNHEALTHY_TAG=v2 expect_release_to_fail v2 ''
  AFTER_RELEASE_COMMAND=false expect_release_to_fail v2 second

  [ "$(describe_installed_units)" = "$units_before" ] || fail 'a failed release changed the installed units'
  [ ! -s "$FAKE_SYSTEMCTL_LOG" ] || fail 'a failed release touched systemd'
  expect_installed first 'Hello from the first release.' '*-*-* 01:00:00'
}

it_puts_the_previous_units_back_when_systemd_refuses_the_new_ones() {
  release v1 first
  local units_before
  units_before=$(describe_installed_units)
  FAKE_REFUSED_UNIT=release-refused.timer expect_release_to_fail v2 refused
  [ "$(describe_installed_units)" = "$units_before" ] || fail 'the previous units are not back as they were'
  expect_installed first 'Hello from the first release.' '*-*-* 01:00:00'
}

it_removes_units_a_release_does_not_have() {
  touch "$nuwa_own_unit" "$other_app_unit"
  release v1 first
  release v0 ''
  expect_no_app_units
  expect_line "$FAKE_SYSTEMCTL_LOG" 'disable --now release-greeting.timer'
  local kept_unit
  for kept_unit in "$nuwa_own_unit" "$other_app_unit"; do
    [ -e "$kept_unit" ] || fail "it removed $kept_unit, which is not the app's"
  done
}

it_finishes_a_unit_change_that_was_cut_off() {
  release v1 first
  mv "$APP_DIRECTORY/host-units" "$APP_DIRECTORY/host-units.previous"
  release v0 ''
  expect_no_app_units
}

it_refuses_units_it_cannot_install() {
  release v1 first
  : >"$FAKE_DOCKER_LOG"
  write_host_directory "$APP_DIRECTORY/host" second
  mv "$APP_DIRECTORY/host/app-units/greeting.timer" "$APP_DIRECTORY/host/app-units/backup.timer"
  expect_refusal "deploy/units/backup.timer has the name of a unit nuwa installs itself; rename it."
  rm "$APP_DIRECTORY"/host/app-units/*.{timer,service}
  expect_refusal "HOST_UNITS names deploy/units, which has no .service or .timer file."
  [ ! -s "$FAKE_DOCKER_LOG" ] || fail 'the release began before its units were checked'
  expect_installed first 'Hello from the first release.' '*-*-* 01:00:00'
}

it_tells_when_a_release_is_running() {
  release v1 first
  expect_no_release_running

  echo "-- releases v2, which takes a while"
  write_host_directory "$APP_DIRECTORY/host" second
  FAKE_SLOW_TAG=v2 setsid "$APP_DIRECTORY/host/activate-release.sh" v2 "$registry" >/dev/null 2>&1 &
  local cut_off_release=$!
  wait_for_a_release_to_run
  echo "   release.lock is held: a release is running"

  echo "-- cuts it off"
  kill -KILL -- "-$cut_off_release"
  wait "$cut_off_release" 2>/dev/null || true
  [ -e "$APP_DIRECTORY/.env.previous" ] || fail 'the release was not cut off part way'
  expect_no_release_running
}

it_follows_the_version_released_on_request() {
  export RELEASE_ON=request RELEASE_REQUESTER_UID
  RELEASE_REQUESTER_UID=$(id -u)
  stage v1.0.0 first
  stage v1.1.0 second
  stage v1.2.0 ''

  request v1.0.0 released
  expect_installed first 'Hello from the first release.' '*-*-* 01:00:00'
  FAKE_UNHEALTHY_TAG=v1.1.0 request v1.1.0 rolled-back
  expect_installed first 'Hello from the first release.' '*-*-* 01:00:00'
  request v1.1.0 released
  expect_installed second 'Hello from the second release.' '*-*-* 05:00:00'
  request v1.2.0 released
  expect_no_app_units
  request v1.0.0 released
  expect_installed first 'Hello from the first release.' '*-*-* 01:00:00'

  echo "-- asks for v1.1.0, which takes a while"
  echo v1.1.0 >"$request_dir/version"
  FAKE_SLOW_TAG=v1.1.0 setsid "$APP_DIRECTORY/host/handle-release-request.sh" >/dev/null 2>&1 &
  local cut_off_handler=$!
  wait_for_a_release_to_run
  echo "   release.lock is held: a release is running"
  kill -KILL -- "-$cut_off_handler"
  wait "$cut_off_handler" 2>/dev/null || true
  expect_no_release_running
  unset RELEASE_ON
}

# Docker is faked here, so a broken guard shows up as a recorded call and starts nothing.
it_boots_systemd_nowhere_but_on_github_actions() {
  expect_no_systemd_test
  expect_no_systemd_test GITHUB_ACTIONS=true
  expect_no_systemd_test GITHUB_ACTIONS=true RUNNER_ENVIRONMENT=self-hosted
  if "$test_dir/systemd/check-host-units.sh" 2>/dev/null; then fail 'the systemd checks ran outside their container'; fi
  ! grep -q run-systemd-tests "$nuwa_root/package.json" "$nuwa_root/ptah.config.json" ||
    fail 'a command run on a laptop includes the systemd tests'
}

expect_no_systemd_test() {
  local refusal
  if refusal=$(env -u GITHUB_ACTIONS -u RUNNER_ENVIRONMENT "$@" "$test_dir/run-systemd-tests.sh" 2>&1); then
    fail "the systemd tests ran with [$*]"
  fi
  echo "   with [$*]: $refusal"
  [[ $refusal == *'only on GitHub Actions.' ]] || fail 'the refusal does not say where it may run'
  [ ! -s "$FAKE_DOCKER_LOG" ] || fail 'it called Docker before refusing'
}

start_a_fresh_host() {
  rm -rf "${scratch_dir:?}"/*
  mkdir -p "$SYSTEMD_DIRECTORY" "$HOST_CONFIG_DIRECTORY"
  touch "$FAKE_SYSTEMCTL_LOG" "$FAKE_DOCKER_LOG"
  prepare_the_host
}

stage() {
  local version=$1 units=$2 incoming=$APP_DIRECTORY/releases/$1.incoming
  mkdir -p "$incoming"
  touch "$incoming/docker-compose.yml"
  write_host_directory "$incoming/host" "$units"
  "$incoming/host/stage-release.sh" "$version" "$registry" >/dev/null
  echo "release/app:$version" >>"$FAKE_ECR_IMAGES"
  echo "-- stages $version, with ${units:-no} units"
}

request() {
  local version=$1 expected_state=$2
  echo "-- asks for $version"
  echo "$version" >"$request_dir/version"
  timeout 30 "$APP_DIRECTORY/host/handle-release-request.sh" >"$scratch_dir/handler.log" 2>&1 ||
    { cat "$scratch_dir/handler.log"; fail 'the request handler failed'; }
  echo "   $(jq -r '"\(.state): \(.reason)"' "$status_file")"
  [ "$(jq -r .state "$status_file")" = "$expected_state" ] || fail "expected $expected_state"
}

expect_refusal() {
  local refusal
  if refusal=$("$APP_DIRECTORY/host/activate-release.sh" v2 "$registry" 2>&1); then fail 'the units were accepted'; fi
  echo "   $refusal"
  [ "$refusal" = "$1" ] || fail "expected the refusal: $1"
}

describe_installed_units() {
  (cd "$scratch_dir" && find app/host-units systemd -type f -printf '%p %m ' -exec sha256sum {} \; | sort)
}

# The same check the README gives an app's own scripts.
is_release_running() {
  ! flock --nonblock --shared "$release_lock" true
}

expect_no_release_running() {
  ! is_release_running || fail 'release.lock is held with no release running'
  echo "   release.lock is free: no release is running"
}

wait_for_a_release_to_run() {
  local attempt
  for attempt in $(seq 1 100); do
    if is_release_running && grep -q 'compose pull' <(tail -n 1 "$FAKE_DOCKER_LOG"); then return 0; fi
    sleep 0.1
  done
  fail "release.lock was never held (attempt $attempt)"
}

main
